//
//  MarkdownGluedHeadingClickTests.swift
//  final finalTests
//
//  t-e4b78083: a heading typed right under a paragraph with no blank line between (`Alpha body.\n# Glued`) used to be glued onto the
//  paragraph by the block splitter, so the rows held no heading row for it while the CodeMirror page counted a section leader. A Markdown
//  Delete or Duplicate of a section above it then met a leader-count mismatch, flushed and retried, met the same mismatch, and took the old
//  whole-document body. These tests drive the REAL clicks (`performMarkdownEditorFirstDelete`, `performMarkdownEditorFirstDuplicate`)
//  against the REAL CodeMirror page, a real database and the real writer (`MarkdownClickRig`): with the splitter ending the paragraph at
//  the heading, both stay editor-first and the page and the rows agree. The drag (reorder) is in
//  MarkdownEditorFirstReorderTests+GluedHeading.swift. Needs `cd web && pnpm build` first. NOT RUN by the coder.
//
//  Break patch (the one production hunk, in `RawBlockSplitter.consumeContentLine`, BlockParser+Splitting.swift): delete the
//  `flushCurrentBlockIfNotBlank()` call in the branch that starts `else if trimmedLine.hasPrefix("#"), BlockParser.isATXHeadingLine(line)`.
//  FAILS: "took the old body: leader-count mismatch" (the click answers nil), and the premise "the rows have no 'Glued' heading".
//
//  `testDeleteHealsAGluedRowSavedByTheOldSplitterAndLosesNothing` is the path every existing book takes: its rows hold the glued line
//  inside ONE paragraph row, written before this task. It is the only test here that gets there by writing the rows directly; the
//  others let the (new) splitter make the rows. Its set-up does not use the fix: the rig is seeded from a text WITH a blank line before
//  `# Glued` (separate rows whether or not the heading branch exists), the rows are merged into the old shape, and the page is given the
//  glued text. With the branch removed it still gets past every premise and fails at the heal: the click answers nil ("took the old
//  body: the flush did not heal the glued row..."), the rows hold no '# Glued' heading row, and the paragraph row stays `Intro para\n# Glued`.
//
//  t-9d78789e (an ATX heading is a ONE-line block): a line typed straight under `# Glued` is a paragraph row of its own, no longer part of
//  the heading's row (`testDeleteAfterTypingAGluedHeadingAndABodyLineIsEditorFirst`). The two tests at "A heading row with its body line
//  glued under it" start from rows the OLD splitter wrote for `# Bravo\nBravo body.` (ONE heading row holding both lines, with a status,
//  a tag and a word goal): a typing save elsewhere heals the row, and so does the first Delete Section of that chapter itself (its own
//  typing batch), and Cmd-Z brings it back healed; in both the heading row keeps its id and its fields. Break patch for those two and for
//  the typing case above: in `RawBlockSplitter.consume` (BlockParser+Splitting.swift) delete the `flushCurrentBlockIfNotBlank()` call in
//  the `currentBlockIsOneATXHeadingLine` hook; they fail at "the heading row still holds its body line" / "no paragraph row holds".
//
//  Every wait is bounded (`runWithin`): a bug shows as a red "did not finish" test, never a stuck run.
//

import Foundation
import GRDB
import XCTest
@testable import final_final

@MainActor
final class MarkdownGluedHeadingClickTests: XCTestCase {

    private var rig: MarkdownClickRig!

    override func tearDown() async throws {
        rig?.restore()
        rig = nil
        try await super.tearDown()
    }

    /// `# Glued` sits right under `Alpha body.` with no blank line (the splitter used to keep it inside that paragraph).
    private static let gluedBook = "# Alpha\n\nAlpha body.\n# Glued\n\nGlued body.\n\n# Bravo\n\nBravo body."
    /// The same book before the user types the glued heading.
    private static let plainBook = "# Alpha\n\nAlpha body.\n\n# Bravo\n\nBravo body."

    // MARK: - Helpers

    /// The non-blank lines of a Markdown text: what the page and the rows are compared by (blank lines carry no content).
    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The page's text with any hidden markers stripped, blank lines kept, the read bounded (`evaluateJavaScript` has no timeout of its own).
    private func pageRecordText() async throws -> String {
        let read = await runWithin(10) { try? await self.rig.pageText() }
        let page = try XCTUnwrap(try XCTUnwrap(read, "reading the page's text did not finish within 10 s"), "the page's text could not be read")
        return MarkdownLeaderMap.recordText(fromRaw: page)
    }

    /// The page's non-blank lines (see `pageRecordText`).
    private func pageLines() async throws -> [String] {
        Self.lines(try await pageRecordText())
    }

    private func headingTitles() throws -> [String] {
        try rig.writerRig.rows().filter { $0.blockType == .heading }.map(\.textContent)
    }

    /// Everything the click started has finished, bounded.
    private func settle() async {
        let settled: Void? = await runWithin(25) { await self.rig.settleEverything() }
        XCTAssertNotNil(settled, "settling everything the click started did not finish within 25 s (a job or a hold that never ends?)")
    }

    /// The Markdown editor-first Delete click, bounded. nil: the click took the old body (or did not finish: that has its own failure).
    private func delete(_ title: String) async throws -> StructuralUndoController.StructuralOpOutcome? {
        let root = try rig.section(title)
        return try await delete(rootId: root.id)
    }

    /// The same for a heading row named by its id (a row whose text a title cannot find: the old splitter's glued one).
    private func delete(rootId: String) async throws -> StructuralUndoController.StructuralOpOutcome? {
        let controller = rig.controller
        let finished = await runWithin(30) { await controller.performMarkdownEditorFirstDelete(rootId: rootId) }
        guard let outcome = finished else {
            XCTFail("the Delete click did not finish within 30 s")
            return nil
        }
        return outcome
    }

    private func duplicate(_ title: String) async throws -> StructuralUndoController.StructuralOpOutcome? {
        let root = try rig.section(title)
        let controller = rig.controller
        let finished = await runWithin(30) { await controller.performMarkdownEditorFirstDuplicate(rootId: root.id) }
        guard let outcome = finished else {
            XCTFail("the Duplicate click did not finish within 30 s")
            return nil
        }
        return outcome
    }

    // MARK: - Delete

    /// The book is glued from the start (a document that was saved or imported that way): the rows hold a `Glued` heading row, so the page's
    /// three leaders and the rows' three headings match, the Delete of Alpha stays editor-first, and the rows follow the page.
    func testDeleteAboveAGluedHeadingIsEditorFirst() async throws {
        rig = try await MarkdownClickRig(markdown: Self.gluedBook)
        XCTAssertEqual(
            try headingTitles(), ["Alpha", "Glued", "Bravo"],
            "premise: the rows have no 'Glued' heading (the splitter kept it inside the paragraph above)")

        let outcome = try await delete("Alpha")

        XCTAssertEqual(outcome, .performed, "took the old body: leader-count mismatch (the page counts the glued heading, the rows did not)")
        XCTAssertTrue(rig.controller.efEditorKind.values.contains(.markdown), "the entry is not recorded as a Markdown editor-first entry")
        await settle()
        let onPage = try await pageLines()
        XCTAssertEqual(onPage, ["# Glued", "Glued body.", "# Bravo", "Bravo body."], "the page after deleting Alpha")
        XCTAssertEqual(Self.lines(try rig.writerRig.storedText()), onPage, "the rows differ from the page after the settle")
        XCTAssertNotNil(try rig.writerRig.heading("Glued"), "the rows hold no 'Glued' heading after the delete")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "the writer is still held after the settle")
    }

    /// What the user types right under `Alpha body.`, and what must be true after the Delete of Alpha.
    private struct TypedCase {
        let typed: String
        /// The page's non-blank lines after Alpha is deleted.
        let pageAfterDelete: [String]
        /// The stored text of the heading row the typing made: the heading line alone. A body line typed right under the heading is a
        /// paragraph row of its own (t-9d78789e: an ATX heading is a one-line block; until then the line stayed inside the heading's row).
        let headingFragment: String
        /// The text of the paragraph row the line typed under the heading makes; nil when the case types no such line.
        let bodyParagraph: String?
    }

    private static let headingOnly = TypedCase(
        typed: "\n# Glued", pageAfterDelete: ["# Glued", "# Bravo", "Bravo body."], headingFragment: "# Glued", bodyParagraph: nil)
    private static let headingThenBody = TypedCase(
        typed: "\n# Glued\nbody", pageAfterDelete: ["# Glued", "body", "# Bravo", "Bravo body."], headingFragment: "# Glued",
        bodyParagraph: "body")

    /// The real trigger: the user types the heading under the paragraph. The first page call meets the leader-count mismatch, the click
    /// flushes the typing (the B1 retry), and the retry succeeds only if the saved typing made a `Glued` heading row.
    func testDeleteAfterTypingAGluedHeadingIsEditorFirst() async throws {
        try await deleteAfterTyping(Self.headingOnly)
    }

    /// The same, typed the way a person types: the heading and then a line of body under it, all with no blank line.
    func testDeleteAfterTypingAGluedHeadingAndABodyLineIsEditorFirst() async throws {
        try await deleteAfterTyping(Self.headingThenBody)
    }

    private func deleteAfterTyping(_ typedCase: TypedCase) async throws {
        rig = try await MarkdownClickRig(markdown: Self.plainBook)
        XCTAssertEqual(try headingTitles(), ["Alpha", "Bravo"], "premise: the rows start with two headings")
        let typed = try await rig.userTypes(typedCase.typed, after: "Alpha body.")
        XCTAssertTrue(
            typed.contains("Alpha body." + typedCase.typed + "\n"), "premise: the heading was typed right under the paragraph, with no blank line")

        let outcome = try await delete("Alpha")

        XCTAssertEqual(outcome, .performed, "took the old body: the flush of the typing left a leader-count mismatch")
        XCTAssertTrue(rig.controller.efEditorKind.values.contains(.markdown), "the entry is not recorded as a Markdown editor-first entry")
        await settle()
        let onPage = try await pageLines()
        XCTAssertEqual(onPage, typedCase.pageAfterDelete, "the page after deleting Alpha")
        XCTAssertEqual(Self.lines(try rig.writerRig.storedText()), onPage, "the rows differ from the page after the settle")
        let headingFragments = try rig.writerRig.rows().filter { $0.blockType == .heading }.map(\.markdownFragment)
        XCTAssertTrue(
            headingFragments.contains(typedCase.headingFragment),
            "no heading row holds \(typedCase.headingFragment.debugDescription): the typed heading was not saved as one (\(headingFragments))")
        if let body = typedCase.bodyParagraph {
            let paragraphs = try rig.writerRig.rows().filter { $0.blockType == .paragraph }.map(\.markdownFragment)
            XCTAssertTrue(paragraphs.contains(body), "no paragraph row holds \(body.debugDescription): it stayed in the heading row (\(paragraphs))")
        }
    }

    // MARK: - A book saved by the old splitter

    /// The glued heading sits in Bravo's section, under a paragraph, so deleting Alpha (above it) does not remove it. THE SEED of the
    /// old-splitter test: a blank line between `Intro para` and `# Glued`, so the rig's rows are a paragraph row `Intro para` and a
    /// heading row `Glued` with the splitter's heading branch or without it. The test's set-up must not depend on the production fix
    /// (with the branch removed the glued text would parse to no heading row, and the test would fail at its premises instead of at the heal).
    private static let separatedOldBook = "# Alpha\n\nAlpha body.\n\n# Bravo\n\nIntro para\n\n# Glued\n\nGlued body."
    /// The same book as the old splitter saved it and the editor loaded it (the rows assembled with a blank line between rows): the
    /// glued line is inside the paragraph's one row, so only a single newline separates `Intro para` from `# Glued`.
    private static let oldShapeText = "# Alpha\n\nAlpha body.\n\n# Bravo\n\nIntro para\n# Glued\n\nGlued body."

    /// Overwrites the stored rows (made from `separatedOldBook`) with what the splitter BEFORE this task saved for the glued book: no
    /// 'Glued' heading row, and the glued line inside ONE paragraph row `Intro para\n# Glued` (the other rows as they were, the sort
    /// numbers closed up again). The rig's rows are separate with or without the fix (see `separatedOldBook`); this merges them into
    /// the old shape. Returns the id of the paragraph row, which the heal must keep.
    private func rewriteRowsAsTheOldSplitterSavedThem() throws -> String {
        let pid = rig.pid
        let paragraphId: String = try rig.db.write { database in
            let rows = try Block.filter(Block.Columns.projectId == pid).order(Block.Columns.sortOrder).fetchAll(database)
            let glued = try XCTUnwrap(rows.first { $0.blockType == .heading && $0.textContent == "Glued" }, "premise: a 'Glued' heading row")
            var paragraph = try XCTUnwrap(
                rows.first { $0.blockType == .paragraph && $0.markdownFragment == "Intro para" }, "premise: an 'Intro para' paragraph row")
            paragraph.markdownFragment = "Intro para\n# Glued"
            paragraph.textContent = BlockParser.extractTextContent(from: paragraph.markdownFragment, blockType: .paragraph)
            paragraph.recalculateWordCount()
            try paragraph.update(database)
            _ = try glued.delete(database)
            let remaining = try Block.filter(Block.Columns.projectId == pid).order(Block.Columns.sortOrder).fetchAll(database)
            for (index, var row) in remaining.enumerated() where row.sortOrder != Double(index) {
                row.sortOrder = Double(index)
                try row.update(database)
            }
            return paragraph.id
        }
        // The sidebar was read from the rows the rig made; it shows what the old rows hold (two sections).
        rig.editorState.sections = try rig.db.fetchOutlineBlocks(projectId: pid).map { SectionViewModel(from: $0) }
        return paragraphId
    }

    /// Puts the old book into the editor as the app does when it opens a book whose rows the old splitter saved: the editor text is
    /// the rows assembled, so the CodeMirror page (the rig's own `type`, the application's push) and the content record hold the glued
    /// line, and the writer's baseline is the stored rows. Call it after the rows were rewritten to the old shape
    /// (`rewriteRowsAsTheOldSplitterSavedThem`: the page then counts a leader at `# Glued` while the rows hold no heading row for it;
    /// `rewriteBravoAsTheOldSplitterSavedIt`: the heading row holds the body line too).
    private func loadTheOldShapeIntoTheEditor(_ text: String) async throws {
        XCTAssertEqual(try rig.writerRig.storedText(), text, "premise: the old rows assemble to the glued book")
        let pushed = await runWithin(15) { () -> Bool in
            do {
                try await self.rig.type(text)
                return true
            } catch {
                return false
            }
        }
        XCTAssertEqual(pushed, true, "putting the glued book into the page failed or did not finish within 15 s")
        rig.editorState.content = text
        rig.markdownWriter.noteLoaded(text: text, pid: rig.pid)
    }

    /// Every existing book is in this state: its rows were saved by the old splitter, so the glued line sits inside a paragraph row and
    /// there is no heading row for it, while the page (a real CodeMirror page) counts a leader there. A Delete of a section above it meets
    /// the leader-count mismatch and flushes; the flush (the writer parses the page text with the splitter that ends the paragraph at the
    /// heading) turns the one row into a paragraph row that KEEPS its id plus a new heading row, and the retry then matches, so the click
    /// is editor-first. If the click ever took the old route once instead, the end state asserted below is still what must hold: nothing
    /// lost, nothing doubled, the rows equal to the page. Without the splitter's heading branch the flush writes nothing (one row is
    /// still one row), the retry mismatches again and the click answers nil.
    ///
    /// The set-up does not use the fix: the rig is seeded from `separatedOldBook` (separate rows with or without the heading branch),
    /// the rows are then merged into the old shape and the page is given the glued text. So with the branch removed every premise below
    /// still holds and the test fails at the heal (the outcome, the heading row, the kept id), never earlier.
    func testDeleteHealsAGluedRowSavedByTheOldSplitterAndLosesNothing() async throws {
        rig = try await MarkdownClickRig(markdown: Self.separatedOldBook)
        let paragraphId = try rewriteRowsAsTheOldSplitterSavedThem()
        try await loadTheOldShapeIntoTheEditor(Self.oldShapeText)
        let before = try rig.writerRig.rows()
        XCTAssertEqual(
            before.map(\.markdownFragment), ["# Alpha", "Alpha body.", "# Bravo", "Intro para\n# Glued", "Glued body."],
            "premise: the rows are the old splitter's (the glued line inside one paragraph row)")
        XCTAssertEqual(try headingTitles(), ["Alpha", "Bravo"], "premise: no 'Glued' heading row")
        XCTAssertEqual(before.first { $0.id == paragraphId }?.blockType, .paragraph, "premise: the glued row is a paragraph row")
        let pageBefore = try await pageLines()
        XCTAssertEqual(
            pageBefore, ["# Alpha", "Alpha body.", "# Bravo", "Intro para", "# Glued", "Glued body."],
            "premise: the page holds the whole book, with a leader at the glued line")
        let pageTextBefore = try await pageRecordText()
        XCTAssertTrue(
            pageTextBefore.contains("Intro para\n# Glued\n"),
            "premise: the page holds the glued text (no blank line between 'Intro para' and '# Glued'), not the seed's separated one")

        let outcome = try await delete("Alpha")

        XCTAssertEqual(outcome, .performed, "took the old body: the flush did not heal the glued row, so the leader count still mismatched")
        await settle()
        let onPage = try await pageLines()
        XCTAssertEqual(onPage, ["# Bravo", "Intro para", "# Glued", "Glued body."], "the page after deleting Alpha")
        let rows = try rig.writerRig.rows()
        XCTAssertEqual(Self.lines(try rig.writerRig.storedText()), onPage, "the rows differ from the page after the settle")
        XCTAssertEqual(
            rows.filter { $0.blockType == .heading }.map(\.markdownFragment), ["# Bravo", "# Glued"],
            "the rows hold no '# Glued' heading row (or an Alpha row is left)")
        let healed = rows.first { $0.id == paragraphId }
        XCTAssertEqual(healed?.markdownFragment, "Intro para", "the paragraph row did not keep its id and its own text")
        XCTAssertEqual(healed?.blockType, .paragraph, "the kept row is no longer a paragraph")
        let gluedLines = rows.flatMap { $0.markdownFragment.components(separatedBy: "\n") }.filter { $0 == "# Glued" }
        XCTAssertEqual(gluedLines.count, 1, "the heading line must be in the rows exactly once (lost or doubled)")
        XCTAssertFalse(rows.contains { $0.markdownFragment.contains("Alpha") }, "Alpha's rows are still there")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "the writer is still held after the settle")
    }

    // MARK: - A heading row with its body line glued under it (t-9d78789e)

    /// `# Bravo` and its body line with only a newline between them: what the splitter before t-9d78789e saved as ONE heading row
    /// (`# Bravo\nBravo body.`, text `Bravo\nBravo body.`). The rig is seeded from `plainBook` (heading and paragraph rows whether or not
    /// the splitter ends a heading at its line) and its rows are rewritten to this.
    private static let gluedHeadingBook = "# Alpha\n\nAlpha body.\n\n# Bravo\nBravo body."

    /// Gives Bravo a status, a tag and a word goal, then overwrites the stored rows (made from `plainBook`) with what the old splitter saved
    /// for `gluedHeadingBook`: Bravo's heading row holds `# Bravo\nBravo body.` (its text and word count recomputed) and its paragraph row
    /// is gone, the sort numbers closed up. Returns that heading row: its id, fields and word count are what the heal must keep. The set-up
    /// does not use the fix (the seed has a blank line, so its rows are separate with or without the splitter's rule).
    private func rewriteBravoAsTheOldSplitterSavedIt() throws -> Block {
        try rig.writerRig.setMetadata(onHeading: "Bravo", status: .review, tags: ["x"], wordGoal: 500)
        let pid = rig.pid
        let glued: Block = try rig.db.write { database in
            let rows = try Block.filter(Block.Columns.projectId == pid).order(Block.Columns.sortOrder).fetchAll(database)
            var heading = try XCTUnwrap(rows.first { $0.blockType == .heading && $0.textContent == "Bravo" }, "premise: a 'Bravo' heading row")
            let body = try XCTUnwrap(
                rows.first { $0.blockType == .paragraph && $0.markdownFragment == "Bravo body." }, "premise: a 'Bravo body.' paragraph row")
            heading.markdownFragment = "# Bravo\nBravo body."
            heading.textContent = BlockParser.extractTextContent(from: heading.markdownFragment, blockType: .heading)
            heading.recalculateWordCount()
            try heading.update(database)
            _ = try body.delete(database)
            let remaining = try Block.filter(Block.Columns.projectId == pid).order(Block.Columns.sortOrder).fetchAll(database)
            for (index, var row) in remaining.enumerated() where row.sortOrder != Double(index) {
                row.sortOrder = Double(index)
                try row.update(database)
            }
            return heading
        }
        // The sidebar was read from the rows the rig made; it shows what the old rows hold (two sections).
        rig.editorState.sections = try rig.db.fetchOutlineBlocks(projectId: pid).map { SectionViewModel(from: $0) }
        return glued
    }

    /// The premises both tests below share: the rows are the old splitter's (Alpha's two rows and ONE glued heading row with its status,
    /// tag and goal), and the page holds the glued book with a leader at each of its two headings.
    private func assertTheGluedHeadingBookIsLoaded(_ glued: Block) async throws {
        XCTAssertEqual(
            try rig.writerRig.rows().map(\.markdownFragment), ["# Alpha", "Alpha body.", "# Bravo\nBravo body."],
            "premise: the rows are the old splitter's (the body line inside the heading row)")
        XCTAssertEqual(glued.textContent, "Bravo\nBravo body.", "premise: the heading row's text holds the body line")
        XCTAssertTrue(glued.status == .review && glued.tags == ["x"] && glued.wordGoal == 500, "premise: the heading row has its fields")
        let pageText = try await pageRecordText()
        XCTAssertTrue(pageText.contains("# Bravo\nBravo body."), "premise: the page holds the glued text (no blank line under the heading)")
    }

    /// The body line typed under a heading is a paragraph row of its own, and a book saved the old way heals at the first save that diffs
    /// it: the heading row KEEPS its id, status, tag and goal, its text is the heading line alone, and the body line is ONE new paragraph
    /// row; the words are counted once between the two rows. A Delete of the chapter above it is then editor-first.
    ///
    /// Break patch (BlockParser+Splitting.swift, `RawBlockSplitter.consume`): delete the `flushCurrentBlockIfNotBlank()` call in the
    /// `currentBlockIsOneATXHeadingLine` hook. FAILS: "the heading row still holds its body line" (the parse is one heading block again,
    /// equal to the stored row, so the save writes nothing and the row stays glued).
    func testTypingSaveHealsAHeadingRowWithItsBodyGluedAndKeepsItsId() async throws {
        rig = try await MarkdownClickRig(markdown: Self.plainBook)
        let glued = try rewriteBravoAsTheOldSplitterSavedIt()
        try await loadTheOldShapeIntoTheEditor(Self.gluedHeadingBook)
        try await assertTheGluedHeadingBookIsLoaded(glued)

        // The user types in Alpha's paragraph; the debounced typing save diffs the whole document against the stored rows.
        let typed = try await rig.userTypes(" more", after: "Alpha body.")
        XCTAssertTrue(typed.contains("Alpha body. more\n\n# Bravo\nBravo body."), "premise: the typing is in the page, the glued text unchanged")
        let text = try await pageRecordText()
        let fire = rig.writerRig.schedule(text)
        XCTAssertNotNil(fire, "premise: the re-parse scheduler took the typing (it declined: a lifecycle is armed?)")
        let saved: Void? = await runWithin(25) {
            await fire?.value
            await self.rig.writerRig.settle()
        }
        XCTAssertNotNil(saved, "the typing save did not finish within 25 s")

        let rows = try rig.writerRig.rows()
        let heading = try XCTUnwrap(rows.first { $0.id == glued.id }, "the glued heading row is gone or got a new id: \(rows.map(\.id))")
        XCTAssertEqual(heading.markdownFragment, "# Bravo", "the heading row still holds its body line")
        XCTAssertEqual(heading.textContent, "Bravo", "the heading row's text still holds its body line")
        XCTAssertTrue(heading.status == .review && heading.tags == ["x"] && heading.wordGoal == 500, "the heading lost its status, tag or goal")
        let bodies = rows.filter { $0.markdownFragment == "Bravo body." }
        XCTAssertEqual(bodies.count, 1, "the body line must be in the rows exactly once (lost or doubled): \(rows.map(\.markdownFragment))")
        XCTAssertEqual(bodies.first?.blockType, .paragraph, "the body line is not a paragraph row")
        XCTAssertEqual(
            heading.wordCount + (bodies.first?.wordCount ?? 0), glued.wordCount,
            "the words of the two rows (\(heading.wordCount) + \(bodies.first?.wordCount ?? 0)) differ from the glued row's (\(glued.wordCount))")
        let onPage = try await pageLines()
        XCTAssertEqual(onPage, ["# Alpha", "Alpha body. more", "# Bravo", "Bravo body."], "the page changed under the save")
        XCTAssertEqual(Self.lines(try rig.writerRig.storedText()), onPage, "the rows differ from the page after the save")

        let outcome = try await delete("Alpha")
        XCTAssertEqual(outcome, .performed, "took the old body: the page and the rows disagree after the heal")
        await settle()
        let afterDelete = try await pageLines()
        XCTAssertEqual(afterDelete, ["# Bravo", "Bravo body."], "the page after deleting Alpha")
        XCTAssertEqual(Self.lines(try rig.writerRig.storedText()), afterDelete, "the rows differ from the page after the Delete")
    }

    /// The first thing done in a book saved the old way is a Delete Section of the glued chapter itself: the click's own typing batch
    /// heals the row (the parse of the page text differs from the stored row), so what the delete takes out, and what Cmd-Z brings back,
    /// is the heading row and its paragraph row. The heading comes back with its id, status, tag and goal, the body line once, and the
    /// rows equal the page.
    ///
    /// Break patch: the same as the test above. FAILS: "the heading row still holds its body line after Cmd-Z" (nothing healed the row,
    /// so the undo brought the glued row back).
    func testFirstDeleteOfAGluedChapterHealsAndItsUndoRestoresIdAndMetadata() async throws {
        rig = try await MarkdownClickRig(markdown: Self.plainBook, observesPage: true, routesUndo: true)
        let glued = try rewriteBravoAsTheOldSplitterSavedIt()
        try await loadTheOldShapeIntoTheEditor(Self.gluedHeadingBook)
        try await assertTheGluedHeadingBookIsLoaded(glued)
        let pre = try await rig.pageText()

        let controller = rig.controller
        let finished = await runWithin(30) { await controller.performSectionDelete(rootId: glued.id) }
        XCTAssertEqual(finished, .performed, "the Delete of the glued chapter did not finish within 30 s or was not performed")
        await settle()
        let afterDelete = try await pageLines()
        XCTAssertEqual(afterDelete, ["# Alpha", "Alpha body."], "the page after deleting Bravo")
        XCTAssertEqual(Self.lines(try rig.writerRig.storedText()), afterDelete, "the rows differ from the page after the Delete")

        try await rig.press("undo")
        let restored = try await rig.waitForPage { $0.contains("Bravo body.") }
        XCTAssertTrue(restored.contains("# Bravo"), "Cmd-Z did not bring the chapter back into the page")
        XCTAssertEqual(MarkdownLeaderMap.recordText(fromRaw: restored), MarkdownLeaderMap.recordText(fromRaw: pre), "Cmd-Z changed the text")
        let gateIdle = await rig.waitUntil { self.rig.editorState.structuralGate.isIdle }
        XCTAssertTrue(gateIdle, "the structural gate did not go idle within 5 s after the undo")
        await settle()

        let rows = try rig.writerRig.rows()
        let heading = try XCTUnwrap(rows.first { $0.id == glued.id }, "the heading came back with a new id: \(rows.map(\.id))")
        XCTAssertEqual(heading.markdownFragment, "# Bravo", "the heading row still holds its body line after Cmd-Z")
        XCTAssertTrue(heading.status == .review && heading.tags == ["x"] && heading.wordGoal == 500, "the heading lost its status, tag or goal")
        let bodies = rows.filter { $0.markdownFragment == "Bravo body." }
        XCTAssertEqual(bodies.count, 1, "the body line must be in the rows exactly once (lost or doubled): \(rows.map(\.markdownFragment))")
        XCTAssertEqual(bodies.first?.blockType, .paragraph, "the body line is not a paragraph row")
        let onPage = try await pageLines()
        XCTAssertEqual(onPage, ["# Alpha", "Alpha body.", "# Bravo", "Bravo body."], "the page after Cmd-Z")
        XCTAssertEqual(Self.lines(try rig.writerRig.storedText()), onPage, "the rows differ from the page after Cmd-Z")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "the writer is still held after the undo")
    }

    // MARK: - Duplicate

    func testDuplicateAboveAGluedHeadingIsEditorFirst() async throws {
        rig = try await MarkdownClickRig(markdown: Self.gluedBook, observesPage: true)
        XCTAssertEqual(
            try headingTitles(), ["Alpha", "Glued", "Bravo"],
            "premise: the rows have no 'Glued' heading (the splitter kept it inside the paragraph above)")

        let outcome = try await duplicate("Alpha")

        XCTAssertEqual(outcome, .performed, "took the old body: leader-count mismatch (the page counts the glued heading, the rows did not)")
        XCTAssertTrue(rig.controller.efEditorKind.values.contains(.markdown), "the entry is not recorded as a Markdown editor-first entry")
        await settle()
        let onPage = try await pageLines()
        XCTAssertEqual(Self.lines(try rig.writerRig.storedText()), onPage, "the rows differ from the page after the settle")
        XCTAssertNotNil(try rig.writerRig.heading("Alpha copy"), "the rows hold no 'Alpha copy' heading")
        XCTAssertNotNil(try rig.writerRig.heading("Glued"), "the rows hold no 'Glued' heading")
        XCTAssertEqual(
            try headingTitles().sorted(), ["Alpha", "Alpha copy", "Bravo", "Glued"],
            "the rows should hold Alpha, its copy, Glued and Bravo once each")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "the writer is still held after the settle")
    }
}
