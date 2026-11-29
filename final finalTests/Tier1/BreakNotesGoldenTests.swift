//
//  BreakNotesGoldenTests.swift
//  final finalTests
//
//  Tier 1 (break-zoom-notes, plan v2 P-B0): the push a Notes rebuild sends to Rich Text, written by Swift itself, so the web replay
//  test (web/milkdown/src/__tests__/break-notes-replay.test.ts, P-B1) loads the editor with exactly what the app would load.
//
//  The book is synthetic (never the user's text) and has the shape of the bug reports t-e983bc1f / t-c51215b8: a level-2 chapter with
//  two section breaks, a footnote in the paragraph right after the first break, an empty paragraph saved as `<br />`, a second chapter
//  with a footnote, the Notes section and a one-entry Bibliography written by the app's own bibliography write.
//
//  G1: the book as loaded. G2: the same book after a footnote [^3] was inserted at the end of P3 and the Notes were renumbered by the
//  real `FootnoteSyncService` (its direct-write path, `reconcileNotesBlocks`); the body references are renamed the way the page renames
//  them when it gets the renumber (P3's new [^3] becomes [^2], P7's [^2] becomes [^3]). Each is the output of
//  `ContentView.BlockFetchResult.make(from:)` (the body of `fetchBlocksWithIds`) plus the rows it was built from.
//
//  The file is compared with the committed one (review #22). Different or missing: the test FAILS naming the first difference and
//  writes nothing. To re-record it on purpose, run the test with FF_RECORD_GOLDEN=1 in the test process's environment (from
//  xcodebuild: TEST_RUNNER_FF_RECORD_GOLDEN=1); it then writes the file and fails once with "golden regenerated — commit it".
//  Row ids are made stable (`g01`… for the parsed rows, `gbib01`… for the Bibliography rows,
//  `g2new01`… for the rows the Notes rewrite adds) so the file does not change from run to run.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import GRDB
import Testing
@testable import final_final

/// One row of the golden: what the replay test (BreakNotesReplayTests) needs to rebuild the table with the same ids and sort numbers.
struct BreakNotesGoldenRow: Codable, Equatable {
    let id: String
    let blockType: String
    let headingLevel: Int?
    let textContent: String
    let fragment: String
    let sortOrder: Double
    let isNotes: Bool
    let isBibliography: Bool
    let isPseudoSection: Bool
}

/// One push: `BlockFetchResult.make(from:)`'s output, in the shape `setContentWithBlockIds` takes it, plus the rows.
struct BreakNotesGoldenPush: Codable, Equatable {
    let markdown: String
    let blockIds: [String]
    let bibBoundaryIndex: Int?
    let bibBoundaryEndIndex: Int?
    let expected: [BlockParser.BlockAlignmentMeta]
    let managedBlockIds: [String]
    let rows: [BreakNotesGoldenRow]

    static func == (lhs: BreakNotesGoldenPush, rhs: BreakNotesGoldenPush) -> Bool {
        lhs.markdown == rhs.markdown && lhs.blockIds == rhs.blockIds && lhs.bibBoundaryIndex == rhs.bibBoundaryIndex
            && lhs.bibBoundaryEndIndex == rhs.bibBoundaryEndIndex && lhs.managedBlockIds == rhs.managedBlockIds && lhs.rows == rhs.rows
            && lhs.expected.map { "\($0.blockType)/\($0.nonEmpty)" } == rhs.expected.map { "\($0.blockType)/\($0.nonEmpty)" }
    }
}

struct BreakNotesGoldenFile: Codable, Equatable {
    let note: String
    let loaded: BreakNotesGoldenPush
    let renumbered: BreakNotesGoldenPush

    enum CodingKeys: String, CodingKey {
        case note
        case loaded = "g1"
        case renumbered = "g2"
    }
}

enum BreakNotesGolden {
    /// web/milkdown/src/__tests__/fixtures/break-notes-golden.json, found from this source file.
    static func fileURL(filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent()   // Tier1
            .deletingLastPathComponent()   // final finalTests
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("web/milkdown/src/__tests__/fixtures/break-notes-golden.json")
    }

    static func load() throws -> BreakNotesGoldenFile {
        try JSONDecoder().decode(BreakNotesGoldenFile.self, from: Data(contentsOf: fileURL()))
    }

    /// The synthetic book (plan v2 P-B0). P1…P7 are the body paragraphs; P3 is the paragraph right after the first break.
    static let markdown = """
        ## Impact on Language

        P1 opens the chapter on language.

        P2 closes the opening part.

        <!-- ::break:: -->

        P3 follows the first break and cites a note.[^1]

        P4 is the middle of the second part.

        P5 ends the second part.

        <!-- ::break:: -->

        P6 opens the third part.

        <br />

        # Recognition

        P7 is in the second chapter and cites a note.[^2]

        # Notes

        [^1]: The first note.

        [^2]: The second note.
        """

    /// The Bibliography as `generateBibliographyMarkdown` produces it (heading, entries, no marker), written into the rows by the
    /// app's own bibliography write (`BibliographySyncService.writeBibliographyRows`), which is what flags them `isBibliography`.
    /// A bare `# Bibliography` in parsed markdown is NOT flagged: the parser opens the section only on the
    /// `<!-- ::auto-bibliography:: -->` marker or a title followed by the end marker (`selectBibliographyOpeningIndex`), and the app
    /// never stores either in a fresh book's rows.
    static let bibliography = "# Bibliography\n\nAuthor, A. (2020). A synthetic entry. *Journal of Tests*, 1(1), 1-2.\n\n"

    static func row(_ block: Block) -> BreakNotesGoldenRow {
        BreakNotesGoldenRow(
            id: block.id, blockType: block.blockType.rawValue, headingLevel: block.headingLevel, textContent: block.textContent,
            fragment: block.markdownFragment, sortOrder: block.sortOrder, isNotes: block.isNotes, isBibliography: block.isBibliography,
            isPseudoSection: block.isPseudoSection)
    }

    static func push(_ blocks: [Block]) -> BreakNotesGoldenPush {
        let result = ContentView.BlockFetchResult.make(from: blocks)
        return BreakNotesGoldenPush(
            markdown: result.markdown, blockIds: result.blockIds, bibBoundaryIndex: result.bibBoundaryIndex,
            bibBoundaryEndIndex: result.bibBoundaryEndIndex, expected: result.expectedBlocks,
            managedBlockIds: result.managedBlockIds.sorted(),
            rows: blocks.sorted { $0.sortOrder < $1.sortOrder }.map(row))
    }
}

@Suite("Break + Notes golden: the push a Notes rebuild sends, written by Swift for the web replay (break-zoom-notes P-B0)", .serialized)
@MainActor
struct BreakNotesGoldenTests {

    /// A database holding the synthetic book: the body and Notes parsed with explicit Notes and Bibliography names (no dependence on
    /// the process-wide export settings) with stable ids `g01`, `g02`, …, then the Bibliography written by the app's own bibliography
    /// write, as a citation's bibliography update writes it, its rows renamed `gbib01`, ….
    private func makeBook() throws -> (db: ProjectDatabase, pid: String) {
        let db = try TestFixtureFactory.createTemporary(content: "# Placeholder")
        let pid = try TestFixtureFactory.getProjectId(from: db)
        var blocks = BlockParser.parse(
            markdown: BreakNotesGolden.markdown, projectId: pid,
            bibliographyHeaderName: "Bibliography", graceNames: [], notesHeaderName: "Notes")
        for index in blocks.indices { blocks[index].id = String(format: "g%02d", index + 1) }
        try db.dbWriter.write { database in _ = try Block.deleteAll(database) }
        for block in blocks { try db.insertBlock(block) }
        try db.dbWriter.write { database in
            _ = try BibliographySyncService.writeBibliographyRows(db: database, content: BreakNotesGolden.bibliography, projectId: pid)
        }
        try renameNewRows(db, pid, prefix: "gbib")
        return (db, pid)
    }

    private func rows(_ db: ProjectDatabase, _ pid: String) throws -> [Block] {
        try db.fetchBlocks(projectId: pid).sorted { $0.sortOrder < $1.sortOrder }
    }

    /// Renames the rows a real write just added (random UUIDs) to `<prefix>01`, … in sort order, so the file is the same every run.
    private func renameNewRows(_ db: ProjectDatabase, _ pid: String, prefix: String) throws {
        let fresh = try rows(db, pid).filter { !$0.id.hasPrefix("g") }
        try db.dbWriter.write { database in
            for (index, block) in fresh.enumerated() {
                try database.execute(
                    sql: "UPDATE block SET id = ? WHERE id = ?", arguments: [String(format: "\(prefix)%02d", index + 1), block.id])
            }
        }
    }

    private func setFragment(_ db: ProjectDatabase, _ id: String, _ fragment: String) throws {
        try db.dbWriter.write { database in
            guard var block = try Block.fetchOne(database, key: id) else { return }
            block.markdownFragment = fragment
            block.textContent = fragment
            try block.update(database)
        }
    }

    private func id(of text: String, in blocks: [Block]) throws -> String {
        try #require(blocks.first { $0.markdownFragment.contains(text) }?.id, "no row holds \(text)")
    }

    @Test("G1 and G2 match the committed golden (different or missing: fails; FF_RECORD_GOLDEN=1 re-records it)")
    func goldenMatchesCommittedFile() async throws {
        let (db, pid) = try makeBook()
        let g1Rows = try rows(db, pid)
        // Premise: the parse found the managed sections, or the golden would describe a different book than the bug's.
        #expect(g1Rows.contains { $0.isNotes && $0.blockType == .heading }, "the Notes heading was not flagged isNotes")
        #expect(g1Rows.contains { $0.isBibliography && $0.blockType == .heading }, "the Bibliography heading was not flagged")
        #expect(g1Rows.filter(\.isPseudoSection).count == 2, "both section breaks should be pseudo-section rows")
        let loadedPush = BreakNotesGolden.push(g1Rows)

        // G2: the page inserted [^3] at the end of P3 (the next free label), and the editor's report saved it.
        let paragraph3 = try id(of: "P3 follows", in: g1Rows)
        let paragraph7 = try id(of: "P7 is in", in: g1Rows)
        try setFragment(db, paragraph3, "P3 follows the first break and cites a note.[^1] A new note.[^3]")
        // The real Notes rewrite (direct-write path: no writer configured) renumbers [1, 3, 2] to [1, 2, 3].
        let service = FootnoteSyncService()
        service.configure(database: db, projectId: pid)
        let content = BlockParser.assembleMarkdownForEditor(from: try rows(db, pid))
        service.checkAndUpdateFootnotes(footnoteRefs: ["1", "3", "2"], projectId: pid, fullContent: content)
        await service.flushPendingSync()
        // The page's rename of the body references (its answer to the renumber post), saved by its next report.
        try setFragment(db, paragraph3, "P3 follows the first break and cites a note.[^1] A new note.[^2]")
        try setFragment(db, paragraph7, "P7 is in the second chapter and cites a note.[^3]")
        try renameNewRows(db, pid, prefix: "g2new")
        let g2Rows = try rows(db, pid)
        let g2Defs = g2Rows.filter { $0.isNotes && $0.blockType != .heading }.map(\.markdownFragment)
        #expect(g2Defs.count == 3, "the Notes rewrite should hold three definitions, got \(g2Defs)")
        #expect(g2Defs.last?.contains("The second note.") == true, "the old [^2] text should now be [^3]'s, got \(g2Defs)")
        let renumberedPush = BreakNotesGolden.push(g2Rows)

        let file = BreakNotesGoldenFile(
            note: "Written by final finalTests/Tier1/BreakNotesGoldenTests.swift (break-zoom-notes P-B0). Do not edit by hand.",
            loaded: loadedPush, renumbered: renumberedPush)
        let committed = try? BreakNotesGolden.load()
        guard committed != file else { return }
        guard ProcessInfo.processInfo.environment["FF_RECORD_GOLDEN"] == "1" else {
            let difference = Self.firstDifference(committed, file)
            Issue.record("the committed golden differs from what Swift produces: \(difference). Re-record with FF_RECORD_GOLDEN=1 if intended.")
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let url = BreakNotesGolden.fileURL()
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(file).write(to: url)
            Issue.record("golden regenerated — commit it (\(url.path))")
        }
    }

    /// Where the committed golden and the produced one first part, in words (the push, then the field).
    private static func firstDifference(_ committed: BreakNotesGoldenFile?, _ produced: BreakNotesGoldenFile) -> String {
        guard let committed else { return "the committed file is missing or unreadable" }
        for (name, old, new) in [("g1", committed.loaded, produced.loaded), ("g2", committed.renumbered, produced.renumbered)] where old != new {
            if old.markdown != new.markdown { return "\(name) markdown" }
            if old.blockIds != new.blockIds { return "\(name) blockIds \(old.blockIds) -> \(new.blockIds)" }
            if old.managedBlockIds != new.managedBlockIds { return "\(name) managedBlockIds" }
            if old.bibBoundaryIndex != new.bibBoundaryIndex || old.bibBoundaryEndIndex != new.bibBoundaryEndIndex {
                return "\(name) bibliography boundary"
            }
            if old.rows != new.rows { return "\(name) rows" }
            return "\(name) expected (block types or nonEmpty)"
        }
        return "the note"
    }
}
