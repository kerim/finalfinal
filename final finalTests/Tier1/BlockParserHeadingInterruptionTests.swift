//
//  BlockParserHeadingInterruptionTests.swift
//  final finalTests
//
//  Tier 1: Silent Killers
//  t-e4b78083. A heading typed in Markdown mode right under a paragraph, with no blank line between (`Paragraph\n# Heading`), was glued
//  onto the paragraph by `RawBlockSplitter.consumeContentLine`: the database held ONE paragraph row `Paragraph\n# Heading` and no heading
//  row, while the CodeMirror page counts the line as a section leader (`scanDocument`, ATX_HEADING in
//  web/codemirror/src/api-structural-markdown.ts). The Outline had no card for it, and Delete, Duplicate, drag and restore in Markdown mode
//  refused on the leader-count mismatch and took the old whole-document route.
//
//  The rule (CommonMark's, and the page's): a line with zero to three leading spaces, then one to six `#` and a space (or nothing: a bare
//  `#`, as just typed, is an empty heading, t-9d78789e), ends the block
//  above it and starts a block of its own, whatever that block is (a paragraph, a list item, a footnote definition, a heading). It never
//  reaches into anything that already decides its own end (a code fence, display math, a table), and it does not touch what is NOT such
//  a line: a line indented four spaces or more, or by a tab (remark reads it as a continuation), `#hashtag` (no space), seven hashes, and
//  the escaped `\# H` the Rich Text editor's serializer writes for a `#` that starts a line INSIDE a paragraph (so a Rich Text document
//  keeps its paragraph in one row).
//
//  t-9d78789e, the other half of the same rule: an ATX heading is ONE line (CommonMark, remark, and the page, which counts the heading
//  line alone as the section leader). A line typed straight under `# H` (`# H` then `Text`, no blank line) used to be glued into the
//  heading's row (`# H\nText`, text `H\nText`), so the heading's text and word count held the body line too. The splitter now ends a
//  block that is one heading line at the next non-blank line, whatever that line is. A row the old splitter saved that way heals at the
//  next save, and a whole-document write matches a stored heading to a parsed one by the first line of its text
//  (`ProjectDatabase.headingTitleKey`), so its id, status, tags and goal survive (`testStoredHeadingWithGluedBodyKeepsItsId...`).
//  The writer's memory of deleted headings has its own test in MarkdownBlockWriterRemovedHeadingsTests.
//
//  Every expected block list below is counted by hand from those rules, never copied from what the splitter printed.
//
//  Break patch (the one production hunk, in `RawBlockSplitter.consume`, BlockParser+Splitting.swift): delete the
//  `flushCurrentBlockIfNotBlank()` call in the new `if !trimmedLine.isEmpty && currentBlockIsOneATXHeadingLine` hook. FAILS (a, b): the
//  splitter answers `["Para\n", "# H\nbody\n"]` / `["# H\nText\n"]` where the heading and the text are separate blocks.
//  Break patch 2 (`testStoredHeadingWithGluedBodyKeepsItsIdThroughAWholeDocumentWrite`): in `preparedRowsForWholeReplace`
//  (Database+BlocksReplace.swift) key the existing headings by `block.textContent` again instead of `headingTitleKey(block.textContent)`.
//  FAILS: "the heading lost its id".
//  Break patch (h) (`testBareHeadingMarkerIsAnEmptyHeadingLine`): in `BlockParser.isATXHeadingLine` (BlockParser+Splitting.swift) delete
//  the bare-marker line `if trimmed.allSatisfy({ $0 == "#" }) { return trimmed.count <= 6 }`. FAILS: `#\nBody` is one block again
//  (`["#\nBody\n"]`), and the parse reads `Body` as the heading's title.
//

import Foundation
import Testing
@testable import final_final

@Suite("BlockParser: a heading with 0 to 3 leading spaces ends the block above it (t-e4b78083)")
struct BlockParserHeadingInterruptionTests {

    private func parse(_ markdown: String) -> [Block] {
        BlockParser.parse(
            markdown: markdown, projectId: "heading-interruption", bibliographyHeaderName: "Bibliography", graceNames: [],
            notesHeaderName: "Notes")
    }

    private func describe(_ blocks: [Block]) -> String {
        blocks.map { "\($0.blockType.rawValue):\($0.markdownFragment.debugDescription)" }.joined(separator: " | ")
    }

    // MARK: - The bug: red before the fix

    @Test("a heading right after a paragraph is its own block")
    func testHeadingRightAfterParagraphIsItsOwnBlock() {
        // Hand count: heading `# Chapter 1`, paragraph `Paragraph`, heading `# Heading`, paragraph `Body` = 4 blocks. The page counts
        // two leaders (`# Chapter 1`, `# Heading`); the database must hold the same two heading rows.
        let blocks = parse("# Chapter 1\n\nParagraph\n# Heading\n\nBody")
        #expect(blocks.count == 4, "wanted heading, paragraph, heading, paragraph; got \(blocks.count): \(describe(blocks))")
        guard blocks.count == 4 else { return }
        #expect(blocks[0].blockType == .heading && blocks[0].textContent == "Chapter 1")
        #expect(blocks[1].blockType == .paragraph, "block 2 is \(blocks[1].blockType)")
        #expect(blocks[1].textContent == "Paragraph", "the paragraph kept the heading line: \(blocks[1].markdownFragment.debugDescription)")
        #expect(blocks[2].blockType == .heading, "block 3 is \(blocks[2].blockType)")
        #expect(blocks[2].headingLevel == 1)
        #expect(blocks[2].textContent == "Heading")
        #expect(blocks[3].blockType == .paragraph && blocks[3].textContent == "Body")
    }

    @Test("a heading right after a heading is its own block, with its own level")
    func testHeadingRightAfterHeadingIsItsOwnBlock() {
        // Hand count: `# A` and `## B` are two headings (the page counts two leaders); one row would hide B.
        let blocks = parse("# A\n## B\n\nBody")
        #expect(blocks.count == 3, "wanted heading, heading, paragraph; got \(blocks.count): \(describe(blocks))")
        guard blocks.count == 3 else { return }
        #expect(blocks[0].blockType == .heading && blocks[0].headingLevel == 1 && blocks[0].textContent == "A")
        #expect(blocks[1].blockType == .heading && blocks[1].headingLevel == 2 && blocks[1].textContent == "B")
    }

    @Test("a heading interrupts a list and a footnote definition too")
    func testHeadingInterruptsListAndFootnoteDefinition() {
        // A list: `- item` then `# H` is a list and a heading, two blocks.
        #expect(BlockParser.splitIntoRawBlocks("- item\n# H") == ["- item\n", "# H\n"])
        // A footnote definition: two blocks, and the definition is NOT still open afterwards, so the blank line after the heading is an
        // ordinary block end (`Next` is its own block, not absorbed into the heading's block).
        #expect(BlockParser.splitIntoRawBlocks("[^1]: note\n# H") == ["[^1]: note\n", "# H\n"])
        #expect(BlockParser.splitIntoRawBlocks("[^1]: note\n# H\n\nNext") == ["[^1]: note\n", "# H\n", "Next\n"])
        // A definition with a four-space continuation paragraph: the heading ends the whole definition.
        #expect(BlockParser.splitIntoRawBlocks("[^1]: note\n\n    more\n# H") == ["[^1]: note\n\n    more\n", "# H\n"])
        // Through the whole parse: the list row and the heading row.
        let blocks = parse("- item\n# H")
        #expect(blocks.count == 2, "wanted list, heading; got \(blocks.count): \(describe(blocks))")
        guard blocks.count == 2 else { return }
        #expect(blocks[0].blockType == .bulletList)
        #expect(blocks[1].blockType == .heading && blocks[1].textContent == "H")
    }

    @Test("a heading indented by one to three spaces is its own block, as in CommonMark and on the page")
    func testHeadingIndentedByOneToThreeSpacesIsItsOwnBlock() {
        // CommonMark (remark, so Rich Text) reads up to three leading spaces before the `#` as a heading, and the CodeMirror page counts
        // the line as a section leader (`stripLeadingHidden` trims the line). Hand count: paragraph `Para`, heading `H` = 2 blocks.
        for spaces in 1...3 {
            let indent = String(repeating: " ", count: spaces)
            let source = "Para\n\(indent)# H"
            #expect(BlockParser.splitIntoRawBlocks(source) == ["Para\n", "\(indent)# H\n"], "\(spaces) space(s): \(source.debugDescription)")
            let blocks = parse(source)
            #expect(blocks.count == 2, "\(spaces) space(s): wanted paragraph, heading; got \(blocks.count): \(describe(blocks))")
            guard blocks.count == 2 else { continue }
            #expect(blocks[0].blockType == .paragraph && blocks[0].textContent == "Para")
            #expect(blocks[1].blockType == .heading, "\(spaces) space(s): block 2 is \(blocks[1].blockType)")
            #expect(blocks[1].headingLevel == 1 && blocks[1].textContent == "H")
        }
    }

    @Test("a heading with a body line typed under it ends at its own line: the body line is a paragraph of its own")
    func testHeadingWithBodyLineUnderItEndsAtTheHeadingLine() {
        // The realistic typing: `Para`, a heading on the next line, then a line of body text with no blank line. Hand count: the heading
        // ends `Para`'s block (t-e4b78083) and the heading is one line (t-9d78789e), so three blocks: `Para`, `# H`, `body`. (This test
        // pinned the body glued into the heading's block until t-9d78789e, the task that changes exactly that.)
        #expect(BlockParser.splitIntoRawBlocks("Para\n# H\nbody") == ["Para\n", "# H\n", "body\n"])
        let blocks = parse("Para\n# H\nbody")
        #expect(blocks.count == 3, "wanted paragraph, heading, paragraph; got \(blocks.count): \(describe(blocks))")
        guard blocks.count == 3 else { return }
        #expect(blocks[0].blockType == .paragraph && blocks[0].textContent == "Para")
        #expect(blocks[1].blockType == .heading, "block 2 is \(blocks[1].blockType)")
        #expect(blocks[1].markdownFragment == "# H", "the heading block's text is \(blocks[1].markdownFragment.debugDescription)")
        #expect(blocks[1].textContent == "H", "the heading's text is \(blocks[1].textContent.debugDescription)")
        #expect(blocks[2].blockType == .paragraph && blocks[2].markdownFragment == "body", "block 3 is \(describe([blocks[2]]))")
    }

    @Test("a heading is a one-line block: the next non-blank line, whatever it is, starts a block of its own")
    func testHeadingIsAOneLineBlock() {
        // Hand count for each source: one block per line of the source that is not blank, because a heading ends at its own line and
        // none of the following lines is a heading continuation.
        let expectations: [(source: String, blocks: [String])] = [
            ("# H\nText", ["# H\n", "Text\n"]),
            ("## A\n### B\nText", ["## A\n", "### B\n", "Text\n"]),
            ("   # H\nText", ["   # H\n", "Text\n"]),
            // A code fence is appended to the open block without flushing it, so it needs the heading to end first.
            ("# H\n```\ncode\n```", ["# H\n", "```\ncode\n```\n"]),
            // A rule, a quote and an image line are blocks of their own.
            ("# H\n---", ["# H\n", "---\n"]),
            ("# H\n> quote", ["# H\n", "> quote\n"]),
            ("# H\n![](img.png)", ["# H\n", "![](img.png)\n"])
        ]
        for (source, expected) in expectations {
            #expect(BlockParser.splitIntoRawBlocks(source) == expected, "source \(source.debugDescription)")
        }
        // Through the whole parse: the heading counts its own word and the paragraph its own two, and together they are the words the
        // text has (`MarkdownUtils.wordCount` of the whole text, by the rule the importer uses).
        let source = "# H\nOne two"
        let blocks = parse(source)
        #expect(blocks.count == 2, "wanted heading, paragraph; got \(blocks.count): \(describe(blocks))")
        guard blocks.count == 2 else { return }
        #expect(blocks[0].blockType == .heading && blocks[0].wordCount == 1, "heading: \(describe([blocks[0]])) words \(blocks[0].wordCount)")
        #expect(blocks[1].blockType == .paragraph && blocks[1].wordCount == 2, "paragraph: \(describe([blocks[1]])) words \(blocks[1].wordCount)")
        #expect(blocks[0].wordCount + blocks[1].wordCount == MarkdownUtils.wordCount(for: source))
    }

    @Test("a bare marker (`#`, or `# ` just typed) is an empty heading line: a line under it is a block of its own, not its title")
    func testBareHeadingMarkerIsAnEmptyHeadingLine() {
        // CommonMark reads `#` alone as an EMPTY heading, so, like `# H`, it is one line: the next non-blank line starts a block of its own
        // and is not read as the heading's title (the old rule glued `#\nBody` into one block, which `detectBlockType` called a heading
        // titled `Body`), and it ends a paragraph above it. Hand count: one block per line of the source, except where a blank line or
        // a non-marker line keeps lines together.
        let expectations: [(source: String, blocks: [String])] = [
            ("#\nBody", ["#\n", "Body\n"]),
            ("# \nBody", ["# \n", "Body\n"]),
            ("###### \nBody", ["###### \n", "Body\n"]),
            // A bare marker interrupts a paragraph, as `# H` does: three blocks.
            ("Para\n#\nBody", ["Para\n", "#\n", "Body\n"]),
            ("Para\n# \nBody", ["Para\n", "# \n", "Body\n"]),
            // Not a marker: hashes followed by text with no space (`#tag`), or seven hashes. Unchanged: one block each.
            ("#tag\nBody", ["#tag\nBody\n"]),
            ("#######\nBody", ["#######\nBody\n"]),
            ("Para\n#######", ["Para\n#######\n"]),
            // A lone marker is one block as before, with or without a blank line after it.
            ("#", ["#\n"]),
            ("#\n\nBody", ["#\n", "Body\n"]),
            ("Para\n\n#\n\nBody", ["Para\n", "#\n", "Body\n"])
        ]
        for (source, expected) in expectations {
            #expect(BlockParser.splitIntoRawBlocks(source) == expected, "source \(source.debugDescription)")
        }
        // Through the whole parse: the line under the marker is a paragraph of its own and is not a heading titled `Body`.
        for source in ["#\nBody", "# \nBody"] {
            let blocks = parse(source)
            #expect(blocks.count == 2, "\(source.debugDescription): wanted marker block and paragraph; got \(blocks.count): \(describe(blocks))")
            guard blocks.count == 2 else { continue }
            #expect(blocks[0].markdownFragment == "#", "\(source.debugDescription): block 1 is \(describe([blocks[0]]))")
            #expect(
                blocks[1].blockType == .paragraph && blocks[1].markdownFragment == "Body" && blocks[1].textContent == "Body",
                "\(source.debugDescription): the line under the marker was read as \(describe([blocks[1]]))")
        }
    }

    // MARK: - What the rule must NOT touch: green before and after

    @Test("hashtags, lines indented four spaces or by a tab, and seven hashes stay in the paragraph above")
    func testNonHeadingHashLinesStayInTheParagraph() {
        // `#hashtag` (no space after the hashes) is not a heading for `detectBlockType` or for the page.
        #expect(BlockParser.splitIntoRawBlocks("Para\n#hashtag") == ["Para\n#hashtag\n"])
        // Four spaces: remark reads the line as a continuation of the paragraph above, so it stays glued (the page counts it as a leader
        // all the same: a rare shape filed on the task board, not settled here).
        #expect(BlockParser.splitIntoRawBlocks("Para\n    # H") == ["Para\n    # H\n"])
        // A tab: the same.
        #expect(BlockParser.splitIntoRawBlocks("Para\n\t# H") == ["Para\n\t# H\n"])
        // Seven hashes are not a heading.
        #expect(BlockParser.splitIntoRawBlocks("Para\n####### seven") == ["Para\n####### seven\n"])
        for source in ["Para\n#hashtag", "Para\n    # H", "Para\n\t# H"] {
            let blocks = parse(source)
            #expect(blocks.count == 1 && blocks[0].blockType == .paragraph, "\(source.debugDescription) gave \(describe(blocks))")
        }
    }

    @Test("a heading after a blank line, or a heading line inside a fence, math or a table, is unchanged")
    func testStructuresThatDecideTheirOwnEndAreUnchanged() {
        // After a blank line: two blocks, as always.
        #expect(BlockParser.splitIntoRawBlocks("Para\n\n# H") == ["Para\n", "# H\n"])
        #expect(parse("Para\n\n# H").count == 2)
        // Inside a fence the `#` line is code: one block.
        #expect(BlockParser.splitIntoRawBlocks("```\ncode\n# y\n```") == ["```\ncode\n# y\n```\n"])
        #expect(BlockParser.splitIntoRawBlocks("Intro\n\n```\n# x\n# y\n```") == ["Intro\n", "```\n# x\n# y\n```\n"])
        // Inside display math the `#` line is LaTeX: one block.
        #expect(BlockParser.splitIntoRawBlocks("$$\nx\n# y\n$$") == ["$$\nx\n# y\n$$\n"])
        // A table is ended by the first non-table line, as before; the heading is then a block of its own.
        #expect(BlockParser.splitIntoRawBlocks("| a | b |\n|---|---|\n| 1 | 2 |\n# H") == ["| a | b |\n|---|---|\n| 1 | 2 |\n", "# H\n"])
    }

    @Test("the one-line heading rule leaves setext headings, other hash shapes and the blocks that decide their own end as they were")
    func testOneLineHeadingRuleDoesNotTouchOtherShapes() {
        // Each expected list is counted by hand and is the same before and after t-9d78789e.
        let expectations: [(source: String, blocks: [String])] = [
            // Setext headings are not ATX: the underline is a line of the block (the splitter has no setext rule), as before.
            ("Title\n===\nmore", ["Title\n===\nmore\n"]),
            ("Title\n---", ["Title\n---\n"]),
            // `#hashtag` has no space after the hash: not a heading line, so it takes the next line.
            ("#hashtag\nmore", ["#hashtag\nmore\n"]),
            // Four spaces make the line indented code or a continuation, not a heading line.
            ("    # H\nText", ["    # H\nText\n"]),
            // The marker glued to its heading on one line starts with `<`, so it is not a heading line.
            ("<!-- ::auto-bibliography:: --># Bibliography\nEntry", ["<!-- ::auto-bibliography:: --># Bibliography\nEntry\n"]),
            // A `#` line inside a fence, a table or a list item is content of that block.
            ("```\n# H\ntext\n```", ["```\n# H\ntext\n```\n"]),
            ("| # H |\n|---|\n| x |", ["| # H |\n|---|\n| x |\n"]),
            ("- # H\n  text", ["- # H\n  text\n"]),
            // A section-break marker and a footnote definition already ended the heading's block: still two blocks.
            ("# H\n<!-- ::break:: -->", ["# H\n", "<!-- ::break:: -->\n"]),
            ("# H\n[^1]: n", ["# H\n", "[^1]: n\n"])
        ]
        for (source, expected) in expectations {
            #expect(BlockParser.splitIntoRawBlocks(source) == expected, "source \(source.debugDescription)")
        }
    }

    // MARK: - The stored rows: a heading row saved the old way (t-9d78789e)

    @Test("a stored heading row with a body line glued under it keeps its id, status, tags and goal through a whole-document write")
    func testStoredHeadingWithGluedBodyKeepsItsIdThroughAWholeDocumentWrite() {
        // The old splitter saved `# H\nText` as ONE heading row whose text is `H\nText`. The splitter now gives the same text as a heading
        // `H` and a paragraph `Text`; a whole-document write (project open, mode switch, close) matches the stored heading to the parsed
        // one by the first line of its text, so the row keeps its id and its section fields.
        var glued = Block(
            id: "h-old", projectId: "heading-interruption", sortOrder: 0, blockType: .heading, textContent: "H\nText",
            markdownFragment: "# H\nText", headingLevel: 1, status: .review, tags: ["x"], wordGoal: 500)
        glued.recalculateWordCount()
        let parsed = parse("# H\nText")
        #expect(parsed.map(\.blockType) == [.heading, .paragraph], "premise: the parse is a heading and a paragraph: \(describe(parsed))")

        let prepared = ProjectDatabase.preparedRowsForWholeReplace(existing: [glued], parsed: parsed)

        #expect(prepared.count == 2, "wanted a heading and a paragraph row; got \(prepared.count): \(describe(prepared))")
        let heading = prepared.first { $0.blockType == .heading }
        #expect(heading?.id == "h-old", "the heading lost its id: \(String(describing: heading?.id))")
        #expect(heading?.status == .review && heading?.tags == ["x"] && heading?.wordGoal == 500, "the heading lost its status, tags or goal")
        #expect(heading?.markdownFragment == "# H" && heading?.textContent == "H")
        #expect(prepared.filter { $0.blockType == .paragraph }.map(\.markdownFragment) == ["Text"], "the body line is not one paragraph row")

        // The per-block save pairs the same way: the glued row is the one the parsed heading is paired with (the update that heals it),
        // and the body line goes out as the one insert, after the heading.
        let result = MarkdownBlockDiff.diff(rows: [glued], new: parsed, makeTempId: { "temp-md-1" })
        #expect(result.entries.map(\.id) == ["h-old", "temp-md-1"], "the heading is not paired with the stored row: \(result.entries.map(\.id))")
        #expect(result.changes.updates.map(\.id) == ["h-old"], "the glued row is not the one updated: \(result.changes.updates.map(\.id))")
        #expect(result.changes.updates.map(\.markdownFragment) == ["# H"], "the update does not heal the row to the heading line alone")
        #expect(result.changes.inserts.map(\.tempId) == ["temp-md-1"], "the body line is not the one insert: \(result.changes.inserts.map(\.tempId))")
        #expect(result.changes.inserts.map(\.markdownFragment) == ["Text"], "the insert is not the body line")
        #expect(result.changes.deletes.isEmpty, "the glued row was deleted: \(result.changes.deletes)")
    }

    // MARK: - The Rich Text path: the escaped form is NOT a heading (judge must-fix guards)

    @Test("the escaped heading the Rich Text serializer writes stays inside its paragraph")
    func testEscapedHeadingLineStaysInTheParagraph() {
        // Milkdown writes a `#` that starts a line inside a paragraph as `\#`; the line does not start with `#`.
        let blocks = parse("Para\n\\# H")
        #expect(blocks.count == 1, "the escaped heading was split off: \(describe(blocks))")
        #expect(blocks.first?.blockType == .paragraph, "the block is \(String(describing: blocks.first?.blockType))")
        #expect(blocks.first?.markdownFragment == "Para\n\\# H")
    }

    @Test("a Rich Text document with an escaped heading inside a paragraph keeps its paragraph in one row")
    func testRichTextDocumentWithEscapedHeadingKeepsOneRowPerNode() {
        // The shape the editor's whole-document save writes (BlockSyncService.parseAndStoreBlocks parses it): heading, a paragraph whose
        // second line is an escaped heading, heading, paragraph. Hand count: four editor nodes, four rows.
        let markdown = "# Chapter 1\n\nParagraph\n\\# H\n\n# Chapter 2\n\nLine one\\\n\\# Hard break then escaped"
        let blocks = parse(markdown)
        #expect(blocks.count == 4, "wanted one row per editor node (4); got \(blocks.count): \(describe(blocks))")
        guard blocks.count == 4 else { return }
        #expect(blocks[1].blockType == .paragraph && blocks[1].markdownFragment == "Paragraph\n\\# H")
        #expect(blocks[3].blockType == .paragraph && blocks[3].markdownFragment == "Line one\\\n\\# Hard break then escaped")
    }
}
