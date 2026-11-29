//
//  RichTextSortOrderSpacingTests.swift
//  final finalTests
//
//  t-75d20927: in Rich Text, many paragraphs inserted in one spot (a paste, or a run of Enters) used to halve the gap to the next row
//  each time until positions tied with or passed that row, so a zoom, a Cmd-/ switch or a reopen showed the end of the paste below the
//  paragraph that had followed it. These drive the REAL Rich Text entries (a report through `applyReportBatch`, a zoom/switch batch
//  through `writeTransitionBatch`) and the real writer and database, plus the two places that keep a zoom range across a renumber.
//

import Foundation
import GRDB
import Testing
@testable import final_final

@Suite("Rich Text keeps saved positions apart when many paragraphs go in one spot (t-75d20927)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct RichTextSortOrderSpacingTests {
    static let count = 200
    /// How many paragraphs each paste of the zoom tests carries: enough that each one crosses at least two re-spacings, few enough to stay fast.
    static let zoomedPasteCount = 100
    static let lastChapterPasteCount = 80
    static let threeBlocks = "# Chapter\n\nMiddle paragraph.\n\nLast paragraph."
    static let threeChapters = """
    # Chapter One

    One body.

    # Chapter Two

    Two body.

    Two closing.

    # Chapter Three

    Three body.
    """

    /// Like `threeChapters`, but the last chapter has a second paragraph, so a paste after its first one has a row to crowd against.
    static let lastChapterBook = """
    # Chapter One

    One body.

    # Chapter Two

    Two body.

    Two closing.

    # Chapter Three

    Three body.

    Three closing.
    """

    static func pasted(_ number: Int) -> String { String(format: "Pasted %03d.", number) }

    // MARK: - Helpers

    private func rig(_ content: String) throws -> TestStack {
        let stack = try makeStack(content: content)
        let js = ScriptedJSEvaluator()
        stack.sync.testJSEvaluator = { try await js.evaluate($0) }
        stack.editorState.projectDatabase = stack.db
        stack.editorState.currentProjectId = stack.pid
        return stack
    }

    private func rows(_ db: ProjectDatabase) throws -> [Block] {
        MarkdownBlockDiff.assemblyOrderedNonEmpty(try TestFixtureFactory.fetchBlocks(from: db))
    }

    private func row(_ db: ProjectDatabase, startingWith prefix: String) throws -> Block {
        try #require(try rows(db).first { $0.markdownFragment.hasPrefix(prefix) })
    }

    /// Flags the fixture's Bibliography the way production has it: the "# Bibliography" heading and every row after it carry
    /// `isBibliography`. A bare "# Bibliography" heading in parsed text is NOT flagged (the parser wants a marker or an end marker as
    /// evidence), so the rows are flagged after the fixture is built, as `SectionDeleteRootGuardTests` does.
    private func flagBibliography(_ db: ProjectDatabase) throws {
        let ordered = try rows(db)
        let start = try #require(ordered.firstIndex { $0.markdownFragment.hasPrefix("# Bibliography") }, "the fixture has a Bibliography heading")
        let ids = ordered[start...].map(\.id)
        try db.write { database in
            for id in ids {
                try database.execute(sql: "UPDATE block SET isBibliography = 1 WHERE id = ?", arguments: [id])
            }
        }
    }

    private func insert(_ number: Int, after anchorId: String) -> BlockInsert {
        let text = Self.pasted(number)
        return BlockInsert(tempId: "temp-rt-\(number)", blockType: "paragraph", textContent: text, markdownFragment: text,
                           headingLevel: nil, afterBlockId: anchorId, atDocumentStart: nil)
    }

    /// One paste: paragraph `first` after `anchorId`, every later one after the paragraph before it (the page's own chain).
    private func chain(_ count: Int, startingAt first: Int = 1, after anchorId: String) -> BlockChanges {
        BlockChanges(inserts: (first..<(first + count)).map { insert($0, after: $0 == first ? anchorId : "temp-rt-\($0 - 1)") })
    }

    /// Takes a zoom range on `title`'s chapter from freshly read rows (up to the heading `nextTitle`, or to the end of the document when
    /// nil), as a zoom-in does: the range is stamped at the log's length of THIS moment. Returns the zoom root.
    @discardableResult
    private func zoomInto(_ stack: TestStack, _ title: String, before nextTitle: String?) throws -> Block {
        let root = try row(stack.db, startingWith: title)
        let next = try nextTitle.map { try row(stack.db, startingWith: $0) }
        stack.editorState.zoomedBlockRange = (start: root.sortOrder, end: next?.sortOrder)
        stack.editorState.zoomedSectionId = root.id
        return root
    }

    /// The rows the range selects, in assembly order: `sortOrder >= start` and, when there is an end, `< end` (what every reader does).
    private func rows(in range: (start: Double, end: Double?), _ db: ProjectDatabase) throws -> [String] {
        try rows(db).filter { block in
            block.sortOrder >= range.start && (range.end.map { block.sortOrder < $0 } ?? true)
        }.map(\.markdownFragment)
    }

    private final class Minted { var ids: [String: String] = [:] }

    /// One report through the real Rich Text report path (applyReportBatch -> applyFetchedBatch -> applyAndConfirm -> the writer).
    private func applyReport(_ stack: TestStack, _ changes: BlockChanges) async throws -> [String: String] {
        let (ticket, stamp) = try #require(stack.sync.reserveWriterTurn(database: stack.db, projectId: stack.pid))
        ticket.noteFetched()
        let minted = Minted()
        await stack.sync.applyReportBatch(
            ticket: ticket, stamp: stamp, changes: changes, abandonAfterTurn: { false }, onApplied: { minted.ids = $0 })
        ticket.settleIfOpen(.noBatch)
        return minted.ids
    }

    /// The pasted run reads 1...count, right after the anchor and right before the follower; every saved position strictly increases.
    private func expectPastedRun(
        _ db: ProjectDatabase, count: Int, after anchorPrefix: String, before followerPrefix: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let all = try rows(db)
        let fragments = all.map(\.markdownFragment)
        guard let anchorIndex = fragments.firstIndex(where: { $0.hasPrefix(anchorPrefix) }) else {
            Issue.record("no row starts with \(anchorPrefix)", sourceLocation: sourceLocation)
            return
        }
        let following = Array(fragments[(anchorIndex + 1)...].prefix(count + 1))
        let inOrder = following.count == count + 1
            && Array(following.prefix(count)) == (1...count).map(Self.pasted)
            && following.last?.hasPrefix(followerPrefix) == true
        #expect(inOrder, "rows read back in insert order, all before the block that followed", sourceLocation: sourceLocation)
        let orders = all.map(\.sortOrder)
        #expect(zip(orders, orders.dropFirst()).allSatisfy { $0 < $1 }, "saved positions strictly increase",
                sourceLocation: sourceLocation)
    }

    // MARK: - The bug (T1 to T4)

    @Test("T1: 200 chained inserts in ONE report after the middle block keep insert order, before the block that followed")
    func twoHundredChainedInsertsInOneReport() async throws {
        let stack = try rig(Self.threeBlocks)
        let anchor = try row(stack.db, startingWith: "Middle paragraph.")
        _ = try await applyReport(stack, chain(Self.count, after: anchor.id))
        try expectPastedRun(stack.db, count: Self.count, after: "Middle paragraph.", before: "Last paragraph.")
    }

    @Test("T2: 200 chained inserts as 200 SEPARATE reports (typing Enter after Enter) keep insert order")
    func twoHundredChainedInsertsAsSeparateReports() async throws {
        let stack = try rig(Self.threeBlocks)
        var anchorId = try row(stack.db, startingWith: "Middle paragraph.").id
        for number in 1...Self.count {
            let minted = try await applyReport(stack, BlockChanges(inserts: [insert(number, after: anchorId)]))
            anchorId = try #require(minted["temp-rt-\(number)"], "report \(number) minted its row")
        }
        try expectPastedRun(stack.db, count: Self.count, after: "Middle paragraph.", before: "Last paragraph.")
    }

    @Test("T3: 200 chained inserts in one zoom/switch transition batch keep insert order")
    func twoHundredChainedInsertsInOneTransitionBatch() async throws {
        let stack = try rig(Self.threeBlocks)
        let anchor = try row(stack.db, startingWith: "Middle paragraph.")
        guard let seq = stack.sync.writeTransitionBatch(chain(Self.count, after: anchor.id)) else {
            Issue.record("the transition batch got no writer turn")
            return
        }
        #expect(await stack.sync.awaitTransitionBarrier(through: seq, timeout: 15))
        try expectPastedRun(stack.db, count: Self.count, after: "Middle paragraph.", before: "Last paragraph.")
    }

    @Test("T4a: 200 paragraphs typed one report at a time right above the Bibliography stay in order and stay out of it")
    func paragraphsTypedAboveBibliographyKeepOrder() async throws {
        let stack = try rig("# Chapter\n\nLast body paragraph.\n\n# Bibliography\n\nSmith, J. 2020. A book.")
        try flagBibliography(stack.db)
        #expect(try rows(stack.db).contains { $0.isBibliography }, "premise: the fixture has a Bibliography")
        var anchorId = try row(stack.db, startingWith: "Last body paragraph.").id
        for number in 1...Self.count {
            let minted = try await applyReport(stack, BlockChanges(inserts: [insert(number, after: anchorId)]))
            anchorId = try #require(minted["temp-rt-\(number)"])
        }
        try expectPastedRun(stack.db, count: Self.count, after: "Last body paragraph.", before: "# Bibliography")
        #expect(try rows(stack.db).filter { $0.markdownFragment.hasPrefix("Pasted") }.allSatisfy { !$0.isBibliography && !$0.isNotes })
    }

    @Test("T4b: 200 paragraphs typed one report at a time right above Notes stay in order and stay out of it")
    func paragraphsTypedAboveNotesKeepOrder() async throws {
        let stack = try rig("# Chapter\n\nLast body paragraph.[^1]\n\n# Notes\n\n[^1]: A note.")
        #expect(try rows(stack.db).contains { $0.isNotes }, "premise: the fixture has a Notes section")
        var anchorId = try row(stack.db, startingWith: "Last body paragraph.").id
        for number in 1...Self.count {
            let minted = try await applyReport(stack, BlockChanges(inserts: [insert(number, after: anchorId)]))
            anchorId = try #require(minted["temp-rt-\(number)"])
        }
        try expectPastedRun(stack.db, count: Self.count, after: "Last body paragraph.", before: "# Notes")
        #expect(try rows(stack.db).filter { $0.markdownFragment.hasPrefix("Pasted") }.allSatisfy { !$0.isNotes })
    }

    // MARK: - The zoom range across a re-spacing (T5, T6)

    @Test("T5: a paste that re-spaces the positions while zoomed: the zoom range still covers exactly the zoomed chapter")
    func zoomRangeFollowsTheRespacing() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try row(stack.db, startingWith: "# Chapter Two")
        let three = try row(stack.db, startingWith: "# Chapter Three")
        let anchor = try row(stack.db, startingWith: "Two body.")
        stack.editorState.zoomedBlockRange = (start: two.sortOrder, end: three.sortOrder)

        _ = try await applyReport(stack, chain(Self.count, after: anchor.id))

        let range = try #require(stack.editorState.zoomedBlockRange)
        let inRange = try rows(stack.db).filter { block in
            block.sortOrder >= range.start && (range.end.map { block.sortOrder < $0 } ?? true)
        }
        let expected = ["# Chapter Two", "Two body."] + (1...Self.count).map(Self.pasted) + ["Two closing."]
        #expect(inRange.map(\.markdownFragment) == expected, "the zoom range covers exactly the zoomed chapter after the re-spacing")
    }

    @Test("T6: a close while zoomed, after a paste that re-spaced the positions, replaces exactly the chapter, once")
    func zoomedCloseAfterRespacingReplacesExactlyTheChapter() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try row(stack.db, startingWith: "# Chapter Two")
        let three = try row(stack.db, startingWith: "# Chapter Three")
        let anchor = try row(stack.db, startingWith: "Two body.")
        stack.editorState.zoomedBlockRange = (start: two.sortOrder, end: three.sortOrder)
        // What the close copies at its step 2, BEFORE its flush applies the page's last report: the real capture, not a hand-built anchor.
        let capture = stack.editorState.captureForLifecycle(host: QuitFlushTestSupport.host(webView: nil))
        let captured = try #require(capture.zoomedRange, "the capture carries the zoom range")

        _ = try await applyReport(stack, chain(Self.count, after: anchor.id))

        let chapter = ["# Chapter Two", "Two body."] + (1...Self.count).map(Self.pasted) + ["Two closing.", "Typed just before the close."]
        let prepared = try #require(LifecycleWholeDocumentWrite.prepare(
            content: chapter.joined(separator: "\n\n"), database: stack.db, projectId: stack.pid,
            zoomedRange: captured, zoomedSectionId: two.id))
        let body = LifecycleWholeDocumentWrite.body(prepared)
        _ = try stack.db.write { try body($0) }   // the synchronous helper: `dbWriter.write` picks its async overload in an async test

        let expected = ["# Chapter One", "One body."] + chapter + ["# Chapter Three", "Three body."]
        #expect(try rows(stack.db).map(\.markdownFragment) == expected,
                "the close replaced exactly the zoomed chapter: nothing doubled, nothing of the other chapters lost")
    }

}

// The range follows a re-spacing through the write paths that read it, and the image de-duplication per entry. (An extension of the suite,
// so the suite's own body stays inside the lint limit; the helpers above are private to this file, which the extension shares.)
extension RichTextSortOrderSpacingTests {
    // MARK: - A range stamped after an earlier re-spacing, the write paths that read it (M1 to M4)

    @Test("M2: a zoom range taken AFTER an earlier re-spacing still follows the next one: it covers exactly the zoomed chapter")
    func zoomRangeStampedAfterAnEarlierRespacingFollowsTheNext() async throws {
        let stack = try rig(Self.threeChapters)
        let log = stack.db.sortOrderRenumberLog
        try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        _ = try await applyReport(stack, chain(Self.zoomedPasteCount, after: try row(stack.db, startingWith: "Two body.").id))
        #expect(log.generation > 0, "premise: the first paste re-spaced the positions")

        // Taken again from the fresh rows: now stamped after the first re-spacing, in the numbers it left.
        try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        let generationAfterFirst = log.generation
        let lastOfFirst = try row(stack.db, startingWith: Self.pasted(Self.zoomedPasteCount))
        let second = chain(Self.zoomedPasteCount, startingAt: Self.zoomedPasteCount + 1, after: lastOfFirst.id)
        _ = try await applyReport(stack, second)
        #expect(log.generation > generationAfterFirst, "premise: the second paste re-spaced the positions again")

        let range = try #require(stack.editorState.zoomedBlockRange)
        let expected = ["# Chapter Two", "Two body."] + (1...(2 * Self.zoomedPasteCount)).map(Self.pasted) + ["Two closing."]
        #expect(try rows(in: range, stack.db) == expected,
                "the zoom range, taken after an earlier re-spacing, covers exactly the zoomed chapter after the next one")
    }

    @Test("M3b: a close after two re-spacings, with the range captured after the first, replaces exactly the chapter, once")
    func closeAfterTwoRespacedPastesReplacesExactlyTheChapter() async throws {
        let stack = try rig(Self.threeChapters)
        let log = stack.db.sortOrderRenumberLog
        try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        _ = try await applyReport(stack, chain(Self.zoomedPasteCount, after: try row(stack.db, startingWith: "Two body.").id))
        #expect(log.generation > 0, "premise: the first paste re-spaced the positions")

        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        // What the close copies at its step 2, BEFORE its flush applies the page's last report.
        let capture = stack.editorState.captureForLifecycle(host: QuitFlushTestSupport.host(webView: nil))
        let captured = try #require(capture.zoomedRange, "the capture carries the zoom range")
        let generationAtCapture = log.generation
        let lastOfFirst = try row(stack.db, startingWith: Self.pasted(Self.zoomedPasteCount))
        _ = try await applyReport(stack, chain(Self.zoomedPasteCount, startingAt: Self.zoomedPasteCount + 1, after: lastOfFirst.id))
        #expect(log.generation > generationAtCapture, "premise: the second paste re-spaced the positions again")

        let chapter = ["# Chapter Two", "Two body."] + (1...(2 * Self.zoomedPasteCount)).map(Self.pasted)
            + ["Two closing.", "Typed just before the close."]
        let prepared = try #require(LifecycleWholeDocumentWrite.prepare(
            content: chapter.joined(separator: "\n\n"), database: stack.db, projectId: stack.pid,
            zoomedRange: captured, zoomedSectionId: two.id))
        let body = LifecycleWholeDocumentWrite.body(prepared)
        _ = try stack.db.write { try body($0) }

        let expected = ["# Chapter One", "One body."] + chapter + ["# Chapter Three", "Three body."]
        #expect(try rows(stack.db).map(\.markdownFragment) == expected,
                "the close after two re-spacings replaced exactly the zoomed chapter: nothing doubled, the other chapters untouched")
    }

    @Test("M3c: a close in the LAST chapter (open end) after a re-spacing replaces exactly the chapter, once, and the end stays open")
    func closeInTheLastChapterAfterARespacedPasteKeepsTheOpenEnd() async throws {
        let stack = try rig(Self.lastChapterBook)
        let three = try zoomInto(stack, "# Chapter Three", before: nil)
        let capture = stack.editorState.captureForLifecycle(host: QuitFlushTestSupport.host(webView: nil))
        let captured = try #require(capture.zoomedRange, "the capture carries the zoom range")
        let anchor = try row(stack.db, startingWith: "Three body.")

        _ = try await applyReport(stack, chain(Self.lastChapterPasteCount, after: anchor.id))
        #expect(stack.db.sortOrderRenumberLog.generation > 0, "premise: the paste re-spaced the positions")

        let chapter = ["# Chapter Three", "Three body."] + (1...Self.lastChapterPasteCount).map(Self.pasted)
            + ["Three closing.", "Typed just before the close."]
        let prepared = try #require(LifecycleWholeDocumentWrite.prepare(
            content: chapter.joined(separator: "\n\n"), database: stack.db, projectId: stack.pid,
            zoomedRange: captured, zoomedSectionId: three.id))
        let range = try #require(prepared.range, "the prepared write carries the zoom range")
        #expect(range.end == nil, "the last chapter's range stays open-ended after the re-spacing")
        let body = LifecycleWholeDocumentWrite.body(prepared)
        _ = try stack.db.write { try body($0) }

        let expected = ["# Chapter One", "One body.", "# Chapter Two", "Two body.", "Two closing."] + chapter
        #expect(try rows(stack.db).map(\.markdownFragment) == expected,
                "the close in the last chapter replaced exactly that chapter: nothing doubled or lost, the other chapters untouched")
    }

    @Test("M1: the zoomed range write after a re-spacing replaces exactly the chapter (the range is translated inside the write)")
    func zoomedRangeWriteAfterARespacingReplacesExactlyTheChapter() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        let anchor = try row(stack.db, startingWith: "Two body.")
        // The range as taken, BEFORE the report: raw numbers that the paste's re-spacing is about to change.
        let rawEnd = try #require(stack.editorState.zoomedBlockRangeAnchor).range.end

        _ = try await applyReport(stack, chain(Self.zoomedPasteCount, after: anchor.id))
        #expect(stack.db.sortOrderRenumberLog.generation > 0, "premise: the paste re-spaced the positions")
        #expect(try #require(stack.editorState.zoomedBlockRange).end != rawEnd, "premise: the raw numbers the range was taken at are stale")

        let chapter = ["# Chapter Two", "Two body."] + (1...Self.zoomedPasteCount).map(Self.pasted)
            + ["Two closing.", "Typed just before the write."]
        try stack.editorState.applyZoomedRangeWrite(text: chapter.joined(separator: "\n\n"), db: stack.db, pid: stack.pid)

        let expected = ["# Chapter One", "One body."] + chapter + ["# Chapter Three", "Three body."]
        #expect(try rows(stack.db).map(\.markdownFragment) == expected,
                "the zoomed range write after a re-spacing replaced exactly the zoomed chapter: nothing doubled or lost")
        #expect(try row(stack.db, startingWith: "# Chapter Two").id == two.id, "the zoom root kept its id")
        let range = try #require(stack.editorState.zoomedBlockRange)
        #expect(try rows(in: range, stack.db) == chapter, "the range the write left covers exactly the zoomed chapter")
    }

    @Test("A batch that re-spaces reports how many times, and the log holds exactly those renumbers")
    func renumberCountIsReportedAndLogged() throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.threeBlocks)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let anchor = try row(db, startingWith: "Middle paragraph.")
        let before = db.sortOrderRenumberLog.generation
        let result = try db.applyBlockChangesFromEditor(
            chain(Self.count, after: anchor.id), for: pid, stamp: .unguarded, renumberSortOrdersIfCrowded: true)
        #expect(result.sortOrderRenumbers > 0, "200 chained inserts in one spot re-space at least once")
        #expect(db.sortOrderRenumberLog.generation == before + result.sortOrderRenumbers,
                "every renumber the batch reports is in the log, and nothing else is")
    }

    // MARK: - Image de-duplication per entry (M4)

    private func twoCopiesOfOneImage(_ prefix: String) -> BlockChanges {
        BlockChanges(inserts: (1...2).map { number in
            BlockInsert(tempId: "\(prefix)-\(number)", blockType: "image", textContent: "",
                        markdownFragment: "![alt](media/photo.jpg)", headingLevel: nil, afterBlockId: nil)
        })
    }

    private func imageRows(_ db: ProjectDatabase) throws -> [Block] {
        try TestFixtureFactory.fetchBlocks(from: db).filter { $0.blockType == .image }
    }

    @Test("M4a: a Markdown batch that holds the same image line twice keeps both rows (the Markdown entry does not de-duplicate)")
    func markdownEntryKeepsBothCopiesOfTheSameImage() async throws {
        let stack = try makeStack(content: "# Test")
        guard case .reserved(let turn) = stack.sync.reserveMarkdownTurn(database: stack.db, projectId: stack.pid) else {
            Issue.record("no Markdown turn was reserved")
            return
        }
        let outcome = await stack.sync.applyMarkdownTurn(turn, twoCopiesOfOneImage("temp-md-img"))
        guard case .applied = outcome else {
            Issue.record("expected .applied, got \(outcome)")
            return
        }
        #expect(try imageRows(stack.db).count == 2, "a Markdown document that holds the same image line twice keeps two rows")
    }

    @Test("M4b: a Rich Text report that carries the same image twice is de-duplicated to one row by applyAndConfirm")
    func richTextReportDeduplicatesTheSameImage() async throws {
        let stack = try rig("# Test")
        let minted = try await applyReport(stack, twoCopiesOfOneImage("temp-rt-img"))
        #expect(try imageRows(stack.db).count == 1, "a Rich Text report that sends the same image twice makes one row")
        #expect(minted["temp-rt-img-1"] != nil && minted["temp-rt-img-1"] == minted["temp-rt-img-2"],
                "both temp ids are confirmed to the one row")
    }

    // MARK: - Pieces

    @Test("The translation gives each value the number the renumber gives the first row at or after it")
    func renumberedValueMatchesTheRewrite() {
        let old: [Double] = [1.0, 1.5, 1.5, 2.0]
        #expect(SortOrderRenumberLog.renumbered(0.5, old) == 1)
        #expect(SortOrderRenumberLog.renumbered(1.0, old) == 1)
        #expect(SortOrderRenumberLog.renumbered(1.2, old) == 2)
        #expect(SortOrderRenumberLog.renumbered(1.5, old) == 2)
        #expect(SortOrderRenumberLog.renumbered(2.0, old) == 4)
        #expect(SortOrderRenumberLog.renumbered(3.0, old) == 5)
    }

    @Test("Same-src image inserts in one batch are still de-duplicated on the Rich Text path (guard on)")
    func imageDedupKeptWithTheGuardOn() throws {
        let db = try TestFixtureFactory.createTemporary(content: "# Test")
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let changes = BlockChanges(inserts: [
            BlockInsert(tempId: "temp-img-1", blockType: "image", textContent: "",
                        markdownFragment: "![alt](media/photo.jpg){width=50%}", headingLevel: nil, afterBlockId: nil),
            BlockInsert(tempId: "temp-img-2", blockType: "image", textContent: "",
                        markdownFragment: "![alt](media/photo.jpg){width=75%}", headingLevel: nil, afterBlockId: nil)
        ])
        _ = try db.applyBlockChangesFromEditor(changes, for: pid, stamp: .unguarded, renumberSortOrdersIfCrowded: true)
        let images = try TestFixtureFactory.fetchBlocks(from: db).filter { $0.blockType == .image }
        #expect(images.count == 1, "Same-src image inserts are still de-duplicated on the Rich Text path")
    }
}

// A block put above the zoomed heading (t-ef12ff75, judge must-fix 6): saved as a row just before the heading, so below the zoom range's
// start. The range has to take it in, or every refilter of the zoom would drop it. (An extension of the suite for the same reason as above.)
extension RichTextSortOrderSpacingTests {
    // MARK: - Zoomed front insert and the zoom range (F1 to F3)

    private func frontInsert(_ number: Int, before anchorId: String) -> BlockInsert {
        let text = Self.pasted(number)
        return BlockInsert(tempId: "temp-front-\(number)", blockType: "paragraph", textContent: text, markdownFragment: text,
                           headingLevel: nil, afterBlockId: nil, beforeBlockId: anchorId)
    }

    @Test("F1: a block put above the zoomed heading is saved directly above it, and a refilter of the zoom still includes it")
    func zoomedFrontInsertStaysInsideTheZoomRange() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")

        let minted = try await applyReport(stack, BlockChanges(inserts: [frontInsert(1, before: two.id)]))
        #expect(minted["temp-front-1"] != nil, "the report minted the row")

        #expect(try rows(stack.db).map(\.markdownFragment) == [
            "# Chapter One", "One body.", Self.pasted(1), "# Chapter Two", "Two body.", "Two closing.", "# Chapter Three", "Three body."
        ], "the new block sits directly above the zoomed heading, not at the end of the book")

        let range = try #require(stack.editorState.zoomedBlockRange)
        #expect(try rows(in: range, stack.db) == [Self.pasted(1), "# Chapter Two", "Two body.", "Two closing."],
                "the zoom range now starts at the new block")
        // What the rebuilds of the zoomed content and the block-id push do with that range.
        let zoomed = ContentView.filterBlocksForZoomStatic(
            try TestFixtureFactory.fetchBlocks(from: stack.db), zoomedIds: [two.id], zoomedBlockRange: range)
        #expect(zoomed.map(\.markdownFragment) == [Self.pasted(1), "# Chapter Two", "Two body.", "Two closing."],
                "a refilter while still zoomed keeps the new block")
    }

    @Test("F2: a zoom range recomputed from the heading keeps the new block; one whose heading has moved on falls back to the heading")
    func recomputedZoomStartKeepsTheFrontBlock() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        let one = try row(stack.db, startingWith: "# Chapter One")
        let minted = try await applyReport(stack, BlockChanges(inserts: [frontInsert(1, before: two.id)]))
        let frontId = try #require(minted["temp-front-1"])
        let all = try TestFixtureFactory.fetchBlocks(from: stack.db)
        let front = try #require(all.first { $0.id == frontId })
        let heading = try #require(all.first { $0.id == two.id })

        #expect(stack.editorState.zoomRangeStart(headingSortOrder: heading.sortOrder, allBlocks: all) == front.sortOrder,
                "recomputing from the heading does not reset the start to the heading's number")

        // A stale start far below the heading (a drag of other sections while zoomed moved the heading later): Chapter One's heading sits in
        // the gap, so the start is the heading's number again.
        stack.editorState.zoomedBlockRange = (start: one.sortOrder, end: heading.sortOrder + 3)
        #expect(stack.editorState.zoomRangeStart(headingSortOrder: heading.sortOrder, allBlocks: all) == heading.sortOrder,
                "a section heading in the gap means the old start belongs to other sections")
    }

    @Test("F3: a run of blocks put above the zoomed heading, one report each, keeps them in order and keeps the range on all of them")
    func runOfZoomedFrontInsertsKeepsTheRange() async throws {
        let stack = try rig(Self.threeChapters)
        var anchorId = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three").id
        for number in 1...Self.zoomedPasteCount {
            let minted = try await applyReport(stack, BlockChanges(inserts: [frontInsert(number, before: anchorId)]))
            // The next Return at the start of the zoomed view puts its block above the one just made.
            anchorId = try #require(minted["temp-front-\(number)"], "report \(number) minted its row")
        }
        let fronts = (1...Self.zoomedPasteCount).reversed().map(Self.pasted)
        #expect(try rows(stack.db).map(\.markdownFragment)
                == ["# Chapter One", "One body."] + fronts + ["# Chapter Two", "Two body.", "Two closing.", "# Chapter Three", "Three body."],
                "every new block sits above the one before it, all above the heading")
        let orders = try rows(stack.db).map(\.sortOrder)
        #expect(zip(orders, orders.dropFirst()).allSatisfy { $0 < $1 }, "saved positions strictly increase")
        let range = try #require(stack.editorState.zoomedBlockRange)
        #expect(try rows(in: range, stack.db) == fronts + ["# Chapter Two", "Two body.", "Two closing."],
                "after the re-spacings the range covers all the new blocks and exactly the chapter")
    }
}

// A block put above the zoomed heading that is ITSELF a heading or a section break (t-ef12ff75, judge follow-up F5): the recompute of the
// zoom range from the zoomed heading (`recalculateZoomRangeCountBased`, hierarchy enforcement) used to fall back to the heading's number
// whenever any heading or section break sat between the lowered start and the heading, the new row included.
extension RichTextSortOrderSpacingTests {
    // MARK: - Zoomed front insert that is a heading or a section break (F4 to F7)

    private func headingFrontInsert(before anchorId: String) -> BlockInsert {
        BlockInsert(tempId: "temp-front-h", blockType: "heading", textContent: "Front heading", markdownFragment: "## Front heading",
                    headingLevel: 2, afterBlockId: nil, beforeBlockId: anchorId)
    }

    /// What the recompute of the zoom range does with the rows the zoom took in above its heading, then a refilter, then a close while
    /// zoomed that writes `chapter` (the zoomed document) through the whole-document write the close uses.
    private func expectFrontRowsSurviveRecomputeRefilterAndClose(
        _ stack: TestStack, zoomRoot: Block, frontIds: [String], chapter: [String], sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let all = try TestFixtureFactory.fetchBlocks(from: stack.db)
        let heading = try #require(all.first { $0.id == zoomRoot.id }, sourceLocation: sourceLocation)
        let lowestFront = try #require(all.filter { frontIds.contains($0.id) }.map(\.sortOrder).min(), sourceLocation: sourceLocation)
        let end = try #require(stack.editorState.zoomedBlockRange, sourceLocation: sourceLocation).end

        let start = stack.editorState.zoomRangeStart(headingSortOrder: heading.sortOrder, allBlocks: all)
        #expect(start == lowestFront, "the recompute keeps the start at the lowest new row (\(lowestFront)), not at the heading's number (\(start))",
                sourceLocation: sourceLocation)
        stack.editorState.zoomedBlockRange = (start: start, end: end)

        let range = try #require(stack.editorState.zoomedBlockRange, sourceLocation: sourceLocation)
        let refiltered = ContentView.filterBlocksForZoomStatic(all, zoomedIds: [zoomRoot.id], zoomedBlockRange: range)
        #expect(refiltered.map(\.markdownFragment) == chapter, "a refilter of the zoom after the recompute keeps every new row",
                sourceLocation: sourceLocation)

        // The close while zoomed: step 2's capture, then the whole-document write of the page's text, with one more line typed.
        let capture = stack.editorState.captureForLifecycle(host: QuitFlushTestSupport.host(webView: nil))
        let captured = try #require(capture.zoomedRange, "the capture carries the zoom range", sourceLocation: sourceLocation)
        let written = chapter + ["Typed just before the close."]
        let prepared = try #require(LifecycleWholeDocumentWrite.prepare(
            content: written.joined(separator: "\n\n"), database: stack.db, projectId: stack.pid,
            zoomedRange: captured, zoomedSectionId: zoomRoot.id), sourceLocation: sourceLocation)
        let body = LifecycleWholeDocumentWrite.body(prepared)
        _ = try stack.db.write { try body($0) }

        #expect(try rows(stack.db).map(\.markdownFragment)
                == ["# Chapter One", "One body."] + written + ["# Chapter Three", "Three body."],
                "the close replaced exactly the zoomed rows: each new row is saved once, nothing doubled, the other chapters untouched",
                sourceLocation: sourceLocation)
    }

    @Test("F4: a new block above the zoomed heading that is itself a heading stays in the range through a recompute, and a close saves it once")
    func zoomedFrontHeadingSurvivesRecomputeRefilterAndClose() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        let minted = try await applyReport(stack, BlockChanges(inserts: [headingFrontInsert(before: two.id)]))
        let frontId = try #require(minted["temp-front-h"], "the report minted the row")

        try expectFrontRowsSurviveRecomputeRefilterAndClose(
            stack, zoomRoot: two, frontIds: [frontId],
            chapter: ["## Front heading", "# Chapter Two", "Two body.", "Two closing."])
    }

    @Test("F5: a paste above the zoomed heading whose later row is a section break keeps the whole run in the range through a recompute")
    func zoomedFrontRunWithASectionBreakSurvivesRecompute() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        let breakText = "<!-- ::break:: -->"
        let changes = BlockChanges(inserts: [
            frontInsert(1, before: two.id),
            BlockInsert(tempId: "temp-front-break", blockType: "section_break", textContent: "", markdownFragment: breakText,
                        headingLevel: nil, afterBlockId: "temp-front-1")
        ])
        let minted = try await applyReport(stack, changes)
        let ids = try ["temp-front-1", "temp-front-break"].map { try #require(minted[$0], "the report minted \($0)") }

        let all = try TestFixtureFactory.fetchBlocks(from: stack.db)
        let heading = try #require(all.first { $0.id == two.id })
        let opener = try #require(all.first { $0.id == ids[0] })
        let sectionBreak = try #require(all.first { $0.id == ids[1] })
        #expect(sectionBreak.isPseudoSection, "premise: the second row is a section break")
        #expect(opener.sortOrder < sectionBreak.sortOrder && sectionBreak.sortOrder < heading.sortOrder,
                "premise: both sit above the heading, in order")
        #expect(stack.editorState.zoomRangeStart(headingSortOrder: heading.sortOrder, allBlocks: all) == opener.sortOrder,
                "the section break in the run does not make the recompute fall back to the heading's number")
    }

    @Test("F6: a heading chained after a new block above the zoomed heading in a LATER report stays in the range through a recompute")
    func zoomedFrontHeadingChainedInALaterReportSurvivesRecompute() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        let first = try await applyReport(stack, BlockChanges(inserts: [frontInsert(1, before: two.id)]))
        let openerId = try #require(first["temp-front-1"], "the first report minted the row")

        // Return at the end of that new block, then a heading typed there: its report names the block by its real id.
        let heading = BlockInsert(tempId: "temp-front-h", blockType: "heading", textContent: "Front heading", markdownFragment: "## Front heading",
                                  headingLevel: 2, afterBlockId: openerId)
        let second = try await applyReport(stack, BlockChanges(inserts: [heading]))
        let headingId = try #require(second["temp-front-h"], "the second report minted the row")

        try expectFrontRowsSurviveRecomputeRefilterAndClose(
            stack, zoomRoot: two, frontIds: [openerId, headingId],
            chapter: [Self.pasted(1), "## Front heading", "# Chapter Two", "Two body.", "Two closing."])
    }

    @Test("F7: a lowered start that no front insert made is not kept; a recompute takes the heading's own number")
    func aStartThatWasNeverWidenedIsNotKept() throws {
        let stack = try rig(Self.threeChapters)
        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        let oneBody = try row(stack.db, startingWith: "One body.")
        let all = try TestFixtureFactory.fetchBlocks(from: stack.db)
        let heading = try #require(all.first { $0.id == two.id })

        // A start below the heading with no heading between it and the heading, but no front insert behind it either.
        stack.editorState.zoomedBlockRange = (start: oneBody.sortOrder, end: heading.sortOrder + 3)
        #expect(stack.editorState.zoomRangeStart(headingSortOrder: heading.sortOrder, allBlocks: all) == heading.sortOrder,
                "only a start that a zoomed front insert lowered is kept; this one would pull the previous chapter's text into the zoom")
    }

    // Review fix 4 (break-zoom-notes): an insert whose anchor had no row, placed by the writer's zoomed fallback directly before the
    // zoomed heading (below the range's start), names no heading itself (`afterBlockId` set, no `beforeBlockId`). The writer reports it
    // as an opener (`EditorApplyResult.zoomOpenerInsertIds`), and the widen must count it as one, or the new block drops out of the zoom.
    @Test("review fix 4: a block the zoomed fallback put directly before the zoomed heading lowers the zoom range's start onto it")
    func zoomedFallbackOpenerWidensTheRange() async throws {
        let stack = try rig(Self.threeChapters)
        let two = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        let oneBody = try row(stack.db, startingWith: "One body.")
        // The row the fallback made: directly before the heading, i.e. right after the row before it.
        let minted = try await applyReport(stack, BlockChanges(inserts: [insert(1, after: oneBody.id)]))
        let rowId = try #require(minted["temp-rt-1"], "premise: the row was made")
        let made = try #require(try TestFixtureFactory.fetchBlocks(from: stack.db).first { $0.id == rowId })
        #expect(made.sortOrder < two.sortOrder, "premise: the row sits below the zoom range's start")

        // The insert as the page sent it: chained after a block that never got a row.
        let sent = BlockInsert(tempId: "temp-rt-1", blockType: "paragraph", textContent: Self.pasted(1),
                               markdownFragment: Self.pasted(1), headingLevel: nil, afterBlockId: "temp-ghost", atDocumentStart: nil)
        stack.editorState.widenZoomedBlockRange(
            toCoverFrontInsertsOf: [sent], idMapping: ["temp-rt-1": rowId], database: stack.db, fallbackOpeners: ["temp-rt-1"])

        let range = try #require(stack.editorState.zoomedBlockRange)
        #expect(range.start == made.sortOrder, "the zoom range did not widen onto the block the fallback put before the heading")
        #expect(try rows(in: range, stack.db) == [Self.pasted(1), "# Chapter Two", "Two body.", "Two closing."],
                "the block left the zoom")
    }
}

// The zoomed flush and the block-id push that follows it (t-ef12ff75, round 3, the idle backup's ALIGNMENT MISMATCH): a flush while zoomed
// (idle backup, Save Version, export) writes the page's whole zoomed text over the zoom range and then pushes the ids of the range's rows
// to the page. The page's text begins with the front block, so the ids must begin with its row; the write used to reset the range's start
// to the heading's number, which left the front block's fresh row outside the range and its id out of the push.
extension RichTextSortOrderSpacingTests {
    // MARK: - Zoomed flush after a front insert (Z1 to Z3)

    private final class Pushed { var lists: [[String]] = [] }

    private struct ZoomedFront {
        let stack: TestStack
        let root: Block
        let pushed: Pushed
    }

    /// What the page holds in Chapter Two's zoom after a front block was typed above the heading: that block, then the chapter.
    private func zoomedPageText(front: String) -> String {
        [front, "# Chapter Two", "Two body.", "Two closing."].joined(separator: "\n\n")
    }

    /// A zoom on Chapter Two with a block put above its heading through the real report path (the widening has happened), the block-id
    /// push recorded instead of sent to a page.
    private func zoomedWithFrontBlock() async throws -> ZoomedFront {
        let stack = try rig(Self.threeChapters)
        let root = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        stack.editorState.blockSyncService = stack.sync
        let pushed = Pushed()
        stack.sync.testPushBlockIdsHook = { ids in pushed.lists.append(ids) }
        let minted = try await applyReport(stack, BlockChanges(inserts: [frontInsert(1, before: root.id)]))
        #expect(minted["temp-front-1"] != nil, "the report minted the front row")
        return ZoomedFront(stack: stack, root: root, pushed: pushed)
    }

    /// The text of each id's stored row, "?" for an id no row has: how the page's blocks would be tagged by an id list.
    private func fragments(of ids: [String], _ db: ProjectDatabase) throws -> [String] {
        let blocks = try TestFixtureFactory.fetchBlocks(from: db)
        let byId = Dictionary(blocks.map { ($0.id, $0.markdownFragment) }, uniquingKeysWith: { first, _ in first })
        return ids.map { byId[$0] ?? "?" }
    }

    @Test("Z1: a flush while zoomed pushes the ids in the page's order, the front block's first, and the front block is saved once")
    func zoomedFlushPushesIdsStartingAtTheFrontBlock() async throws {
        let zoomed = try await zoomedWithFrontBlock()
        let (stack, pushed) = (zoomed.stack, zoomed.pushed)
        let page = [Self.pasted(1), "# Chapter Two", "Two body.", "Two closing."]

        await stack.editorState.flushLiveContentToDatabase { stack.zoomedPageRead(zoomedPageText(front: Self.pasted(1))) }

        let ids = try #require(pushed.lists.last, "the flush pushed block ids")
        // The page's first block is the front block: an id list that starts at the heading is withheld by the page's alignment check.
        #expect(try fragments(of: ids, stack.db) == page, "one id per block of the page, the front block's row first")
        #expect(try rows(stack.db).map(\.markdownFragment) == ["# Chapter One", "One body."] + page + ["# Chapter Three", "Three body."],
                "the front block is stored once, directly above the heading")

        // The next flush writes the text again (one more edit in the front block): still once, ids still start at its row.
        await stack.editorState.flushLiveContentToDatabase { stack.zoomedPageRead(zoomedPageText(front: "Edited front.")) }
        let again = try #require(pushed.lists.last)
        #expect(try fragments(of: again, stack.db) == ["Edited front.", "# Chapter Two", "Two body.", "Two closing."])
        #expect(try rows(stack.db).map(\.markdownFragment) == [
            "# Chapter One", "One body.", "Edited front.", "# Chapter Two", "Two body.", "Two closing.", "# Chapter Three", "Three body."],
            "a second flush does not store the front block a second time")
    }

    @Test("Z2: after a flush while zoomed the range still starts at the front block, and a recompute from the heading keeps it there")
    func zoomedFlushKeepsTheRangeOnTheFrontBlock() async throws {
        let zoomed = try await zoomedWithFrontBlock()
        let (stack, root) = (zoomed.stack, zoomed.root)

        await stack.editorState.flushLiveContentToDatabase { stack.zoomedPageRead(zoomedPageText(front: Self.pasted(1))) }

        let all = try TestFixtureFactory.fetchBlocks(from: stack.db)
        let front = try #require(all.first { $0.markdownFragment == Self.pasted(1) }, "the front block's row")
        let heading = try #require(all.first { $0.id == root.id }, "the zoom root kept its id through the flush")
        let range = try #require(stack.editorState.zoomedBlockRange)
        #expect(range.start == front.sortOrder, "the range starts at the front row (\(front.sortOrder)), not the heading (\(heading.sortOrder))")
        // The footnote insertion's and the heading-level enforcement's recompute of the range from the heading.
        #expect(stack.editorState.zoomRangeStart(headingSortOrder: heading.sortOrder, allBlocks: all) == front.sortOrder,
                "a recompute from the heading keeps the start on the front block's fresh row")
        let refiltered = ContentView.filterBlocksForZoomStatic(all, zoomedIds: [root.id], zoomedBlockRange: range)
        #expect(refiltered.map(\.markdownFragment) == [Self.pasted(1), "# Chapter Two", "Two body.", "Two closing."],
                "a refilter while still zoomed (the rebuilds' read of the zoomed rows) keeps the front block")
    }

    // Z2 with a front block that is itself a HEADING. A paragraph in front (Z2) passes `zoomRangeStart`'s gap check whatever `zoomFrontRowIds`
    // holds, because only a heading or section break in the gap can make it fall back to the zoomed heading's number. With a heading in front
    // the check passes only when that row's id is in `zoomFrontRowIds`, and a zoomed flush deletes the old front row and writes a new one with
    // a fresh id: `applyZoomedRangeWrite` must replace the set with the fresh ids. Without that line the recompute does not recognise the fresh
    // heading as one of the zoom's own front rows, takes it for another section's heading that a drag left there, and starts the range at the
    // zoomed heading (the front heading then falls out of the next refilter).
    @Test("Z2b: after a flush while zoomed with a front HEADING, a recompute from the zoomed heading keeps the range on the front heading")
    func zoomedFlushKeepsTheRangeOnAFrontHeading() async throws {
        let stack = try rig(Self.threeChapters)
        let root = try zoomInto(stack, "# Chapter Two", before: "# Chapter Three")
        stack.editorState.blockSyncService = stack.sync
        stack.sync.testPushBlockIdsHook = { _ in }
        let frontHeading = "## Front heading"
        let insert = BlockInsert(
            tempId: "temp-front-h", blockType: "heading", textContent: "Front heading", markdownFragment: frontHeading,
            headingLevel: 2, afterBlockId: nil, beforeBlockId: root.id)
        let minted = try await applyReport(stack, BlockChanges(inserts: [insert]))
        #expect(minted["temp-front-h"] != nil, "the report minted the front heading's row")

        await stack.editorState.flushLiveContentToDatabase {
            stack.zoomedPageRead([frontHeading, "# Chapter Two", "Two body.", "Two closing."].joined(separator: "\n\n"))
        }

        let all = try TestFixtureFactory.fetchBlocks(from: stack.db)
        let front = try #require(all.first { $0.markdownFragment == frontHeading }, "the front heading's row")
        #expect(front.isOutlineHeading, "set-up: the front block is an outline heading (a paragraph would not need the recorded ids)")
        let heading = try #require(all.first { $0.id == root.id }, "the zoom root kept its id through the flush")
        let range = try #require(stack.editorState.zoomedBlockRange)
        #expect(range.start == front.sortOrder,
                "the range starts at the front heading's row (\(front.sortOrder)), not the heading (\(heading.sortOrder))")
        #expect(stack.editorState.zoomRangeStart(headingSortOrder: heading.sortOrder, allBlocks: all) == front.sortOrder,
                "a recompute from the zoomed heading dropped the front heading: its fresh row id is not among the zoom's front rows")
    }

    @Test("Z3: an edit of the front block through the id the flush pushed updates its row instead of adding one")
    func editOfTheFrontBlockAfterAZoomedFlushUpdatesItsRow() async throws {
        let zoomed = try await zoomedWithFrontBlock()
        let (stack, pushed) = (zoomed.stack, zoomed.pushed)
        await stack.editorState.flushLiveContentToDatabase { stack.zoomedPageRead(zoomedPageText(front: Self.pasted(1))) }
        let frontId = try #require(pushed.lists.last?.first, "the flush pushed an id for the page's first block")

        let edit = BlockUpdate(id: frontId, textContent: "Edited front.", markdownFragment: "Edited front.", headingLevel: nil)
        _ = try await applyReport(stack, BlockChanges(updates: [edit]))

        #expect(try rows(stack.db).map(\.markdownFragment) == [
            "# Chapter One", "One body.", "Edited front.", "# Chapter Two", "Two body.", "Two closing.", "# Chapter Three", "Three body."],
            "the front block's row was updated in place: no second row, the heading untouched")
    }
}

/// Feedback round 3 (the doubled book): the zoomed page's read, as the page marks it (`getContentForWholeWrite` answers `zoomed: true`,
/// `mode: 'richtext'`). A zoom range now takes only a read marked so (`EditorViewState.flushLiveContentToDatabase`).
@MainActor
private extension TestStack {
    func zoomedPageRead(_ text: String) -> String {
        sync.lastWholeWriteReadMarks = WholeWriteReadMarks(zoomed: true, richText: true)
        return text
    }
}
