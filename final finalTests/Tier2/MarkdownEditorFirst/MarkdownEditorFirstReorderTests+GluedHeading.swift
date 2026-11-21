//
//  MarkdownEditorFirstReorderTests+GluedHeading.swift
//  final finalTests
//
//  t-e4b78083: a heading typed right under a paragraph with no blank line between (`Alpha body.\n# Glued`) used to be glued onto the
//  paragraph by the block splitter. The rows then held no heading row for it, the Outline sidebar had no card for it, and a Markdown drag
//  of a section above it met a leader-count mismatch and took the old whole-document body. This drives a real drag
//  (`performSectionReorderDetailed`) against the REAL CodeMirror page, a real database and the real writer (`MarkdownClickRig`): with the
//  splitter ending the paragraph at the heading, the sidebar shows the `Glued` card, the drag stays editor-first, and the page and the
//  rows agree afterwards. The Delete and Duplicate clicks are in MarkdownGluedHeadingClickTests.swift. Needs `cd web && pnpm build` first.
//  NOT RUN by the coder.
//
//  Break patch (the one production hunk, in `RawBlockSplitter.consumeContentLine`, BlockParser+Splitting.swift): delete the
//  `flushCurrentBlockIfNotBlank()` call in the branch that starts `else if trimmedLine.hasPrefix("#"), BlockParser.isATXHeadingLine(line)`.
//  FAILS: "the sidebar has no card for the glued heading" and "the drag took the old body".
//
//  Every wait is bounded (`runWithin`): a bug shows as a red "did not finish" test, never a stuck run.
//

import Foundation
import XCTest
@testable import final_final

extension MarkdownEditorFirstReorderTests {

    /// `# Glued` sits right under `Alpha body.` with no blank line (the splitter used to keep it inside that paragraph).
    static let bookWithGluedHeading = "# Alpha\n\nAlpha body.\n# Glued\n\nGlued body.\n\n# Bravo\n\nBravo body."

    // The drag of Alpha to just after Bravo: Alpha's section is `# Alpha` and `Alpha body.` (it ends at the glued `# Glued`, a section of
    // its own), so the book reads Glued, Bravo, Alpha afterwards, on the page and in the rows.
    func testDragAboveAGluedHeadingIsEditorFirst() async throws {
        let rig = try await MarkdownClickRig(markdown: Self.bookWithGluedHeading, observesPage: true)
        self.rig = rig
        rig.installReparseHost()
        XCTAssertEqual(
            rig.editorState.sections.map(\.title), ["Alpha", "Glued", "Bravo"],
            "the sidebar has no card for the glued heading (the splitter kept it inside the paragraph above)")

        let dragged = await runWithin(30) { try? await self.drop("Alpha", after: "Bravo") }
        let drag = try XCTUnwrap(try XCTUnwrap(dragged, "the drag did not finish within 30 s"), "the drop could not be planned")

        XCTAssertEqual(drag.outcome, .performed, "the drag ended \(drag.outcome)")
        XCTAssertTrue(drag.editorFirst, "the drag took the old body")
        let settled: Void? = await runWithin(25) { await rig.settleEverything() }
        XCTAssertNotNil(settled, "settling everything the drag started did not finish within 25 s (a job or a hold that never ends?)")

        let read = await runWithin(10) { try? await self.pageContentLines() }
        let pageLines = try XCTUnwrap(try XCTUnwrap(read, "reading the page's text did not finish within 10 s"), "the page's text could not be read")
        XCTAssertEqual(
            pageLines, ["# Glued", "Glued body.", "# Bravo", "Bravo body.", "# Alpha", "Alpha body."], "the page is not in the dragged order")
        let storedLines = Self.contentLines(try rig.writerRig.storedText())
        XCTAssertEqual(storedLines, pageLines, "the rows differ from the page after the settle")
        XCTAssertNil(rig.editorState.pendingReorder, "the sidebar overlay was not lifted by the settle")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "hold still up after settle")
    }
}
