//
//  BreakNotesReplayTests.swift
//  final finalTests
//
//  Tier 1 (break-zoom-notes, plan v2 P-B2; bugs t-e983bc1f "§ card after Notes" and t-c51215b8 "lost paragraph after a break"): the page
//  reports the web test recorded (web/milkdown/src/__tests__/break-notes-replay.test.ts, P-B1; files in
//  final finalTests/Fixtures/BreakNotesReplay/<S>.json) replayed through the REAL intake: `ReportApplier.receive` →
//  `DocumentWriter.applyEditorBatch` → `applyBlockChangesFromEditor`, on a database holding the golden rows (G1 of
//  web/milkdown/src/__tests__/fixtures/break-notes-golden.json, written by BreakNotesGoldenTests) under their exact ids and sort numbers.
//
//  The page named a row `perm-<report>-<k>` once the test's stand-in for Swift acknowledged the k-th insert of that report; here each
//  such name is translated to the id this Swift run gave that insert (read from the real acknowledgement the applier sends). A push of
//  G2 first rewrites the Notes and Bibliography rows to G2's, as Swift's Notes rewrite does (the page's Notes push keeps its own body
//  blocks and takes only those runs).
//
//  What each scenario asserts, after the last report is applied:
//    - "rows and page disagree at index i: rows=… page=…": the rows with a non-empty fragment, in the order a reopen reads them, are the
//      page's top-level blocks (a blank page paragraph whose row has an empty fragment, or none, is left out: it holds nothing);
//    - "page text missing from rows: …": every text the scenario typed is in some row.
//  Outcomes (plan v2): a page row after Notes/Bibliography confirms bug A; a page block with no row (a rejected insert, or typing into a
//  withheld block that never reached a row) is F-B2's case; nothing failing means B is not reproduced here.
//
//  Diagnosis round: S12 and S13 (a paragraph whose saved row was still EMPTY when Swift read the rows for a Notes push, and typing
//  that reached the page after that read) lose the typed paragraph on the PAGE (the web test's (a) fails), while the rows keep its text:
//  their replay shows "rows and page disagree". S14 is their control (the typing saved before the read). The empty line saved as
//  `<br />` gets its own test, `ghostRowsAreNone`, and is left out of `rowsEqualThePage`'s comparison so later disagreements still show.
//
//  Fix round (t-c51215b8): B1 (a Notes push keeps a user block it does not name), B2 (a `<br />` row aligns with the page's blank
//  paragraph) and R1 (the re-tag after a whole-document write gives a withheld block a temp id and deletes the pushed id no block
//  took). The recordings were made with those fixes, so S12, S13 and ghostRowsAreNone are now their regressions. S15 is R1's: a
//  whole-document write (`ReplayRig.wholeDocumentWrite`, the real parse and `replaceBlocks`) between whose read and re-tag a block is
//  emptied, typing into it, then a Notes push; were it recorded without R1, the typing would go to an id no row has and the rows
//  would keep the old copy.
//
//  What guards what (review #23): this file replays FROZEN recordings, so it cannot catch a regression of the web side of B1 or R1
//  (the page's Notes merge, the page's re-tag): a broken page would still be replayed from the committed reports. Those are guarded by
//  the web replay test's drift check (each run compares its reports with the committed recording) and its check (a) (every typed text
//  is still on the page), and by their own web unit tests (rebuild-unnamed-user-blocks.test.ts, retag-whole-document-write.test.ts).
//  This file guards the Swift side on the recorded reports: the real report applier and writer, B2's alignment of a `<br />` row,
//  F1's placement of an insert whose anchor has no row, and S15's whole-document write through the real parse and `replaceBlocks`.
//
//  S16 (feedback round): two breaks under one heading, typing after each, a new paragraph after each, typing while the Notes push
//  is built, then the push (the user's book shape).
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import GRDB
import Testing
import WebKit
@testable import final_final

/// A real `BlockSyncService` (its `ReportApplier` and `DocumentWriter`) on a database holding the golden rows, with a scripted page that
/// keeps every acknowledgement's id mapping (ReportRig, Tier2/ReportApplierTests.swift, records only their counts).
@MainActor
private final class ReplayRig {
    let db: ProjectDatabase
    let pid: String
    let sync = BlockSyncService()
    let view = WKWebView()
    let session = "s1"
    var outbox: [Int: BlockChanges] = [:]
    /// Every temp id → row id mapping the applier sent the page.
    private(set) var swiftIds: [String: String] = [:]

    init(golden: BreakNotesGoldenPush) throws {
        db = try TestFixtureFactory.createTemporary(content: "# Placeholder")
        pid = try TestFixtureFactory.getProjectId(from: db)
        try Self.replaceRows(db, pid, with: golden.rows)
        sync.configure(database: db, projectId: pid, webView: view)
        sync.reportApplier.dropEvery = nil
        sync.reportApplier.gapFetchDisabled = false
        sync.testJSEvaluator = { [weak self] script in self?.answer(script) }
    }

    static func block(_ row: BreakNotesGoldenRow, _ pid: String) throws -> Block {
        let type = try #require(BlockType(rawValue: row.blockType), "unknown block type \(row.blockType) in the golden")
        return Block(
            id: row.id, projectId: pid, sortOrder: row.sortOrder, blockType: type, textContent: row.textContent,
            markdownFragment: row.fragment, headingLevel: row.headingLevel, isBibliography: row.isBibliography, isNotes: row.isNotes,
            isPseudoSection: row.isPseudoSection)
    }

    static func replaceRows(_ db: ProjectDatabase, _ pid: String, with rows: [BreakNotesGoldenRow]) throws {
        let blocks = try rows.map { try block($0, pid) }
        try db.dbWriter.write { database in
            _ = try Block.deleteAll(database)
            for var block in blocks { try block.insert(database) }
        }
    }

    /// Swift's Notes rewrite before the push: the Notes and Bibliography rows become G2's (ids, sort numbers, text and flags).
    func rewriteManagedRows(to golden: BreakNotesGoldenPush) throws {
        let managed = try golden.rows.filter { $0.isNotes || $0.isBibliography }.map { try Self.block($0, pid) }
        try db.dbWriter.write { database in
            _ = try Block.filter(Block.Columns.isNotes == true || Block.Columns.isBibliography == true).deleteAll(database)
            for var block in managed { try block.insert(database) }
        }
    }

    private func answer(_ script: String) -> Any? {
        if script.contains("reportOutboxSince") {
            let entries = outbox.keys.sorted().map { number -> [String: Any] in
                let json = String(data: (try? JSONEncoder().encode(outbox[number])) ?? Data(), encoding: .utf8) ?? "{}"
                return ["es": number, "json": json, "detectedAt": 0]
            }
            let reply: [String: Any] = ["session": session, "lastEs": outbox.keys.max() ?? 0, "entries": entries]
            return String(data: (try? JSONSerialization.data(withJSONObject: reply)) ?? Data(), encoding: .utf8)
        }
        if script.contains("ackReports"), let range = script.range(of: "ackReports(") {
            let tail = script[range.upperBound...]
            if let close = tail.firstIndex(of: ")"),
               let object = try? JSONSerialization.jsonObject(with: Data(tail[..<close].utf8)) as? [String: Any],
               let mapping = object["idMapping"] as? [String: String] {
                swiftIds.merge(mapping) { _, new in new }
            }
            return "1"
        }
        if script.contains("flushReports") {
            return "{\"session\":\"\(session)\",\"through\":\(outbox.keys.max() ?? 0),\"held\":false,\"enabled\":true}"
        }
        return nil
    }

    func post(_ number: Int, _ changes: BlockChanges) {
        outbox[number] = changes
        sync.reportApplier.receive(IncomingReport(number: number, session: session, changes: changes, detectedAt: 0), via: .message)
    }

    /// t-c51215b8 (R1, S15): Swift's whole-document write of the page's text (`flushContentToDatabase`'s unzoomed body: the parse it
    /// makes, then `replaceBlocks`, which keeps heading ids by title and gives every other row a fresh id). Returns the new rows' ids in
    /// alignment order (`BlockParser.alignmentPairs`, the order `pushBlockIds` sends them in).
    func wholeDocumentWrite(_ markdown: String) throws -> [String] {
        let blocks = BlockParser.parse(
            markdown: markdown, projectId: pid, existingSectionMetadata: nil,
            notesHeaderName: try? db.fetchNotesHeadingTitle(projectId: pid))
        try db.replaceBlocks(blocks, for: pid)
        return BlockParser.alignmentPairs(try rows()).map(\.id)
    }

    func decided() -> Int { sync.reportApplier.decidedThrough(session: session) }

    func rows() throws -> [Block] { try BlockParser.assemblySorted(db.fetchBlocks(projectId: pid)) }

    func waitUntil(_ seconds: Double = 5, _ condition: () throws -> Bool) async rethrows -> Bool {
        let end = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while ContinuousClock.now < end {
            if try condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return try condition()
    }
}

/// One recorded scenario (the JSON the web test writes).
private struct BreakNotesRecording {
    struct PageBlock {
        let id: String
        let type: String
        let text: String
    }

    let events: [[String: Any]]
    let pageTopLevel: [PageBlock]
    let expectedTexts: [String]

    static func url(_ scenario: String, filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent()   // Tier1
            .deletingLastPathComponent()   // final finalTests
            .appendingPathComponent("Fixtures/BreakNotesReplay/\(scenario).json")
    }

    static func load(_ scenario: String) throws -> BreakNotesRecording {
        let data = try Data(contentsOf: url(scenario))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any], "\(scenario).json is not an object")
        let events = try #require(object["events"] as? [[String: Any]], "\(scenario).json has no events")
        let page = try #require(object["pageTopLevel"] as? [[String: Any]], "\(scenario).json has no pageTopLevel").map {
            PageBlock(id: $0["id"] as? String ?? "", type: $0["type"] as? String ?? "", text: $0["text"] as? String ?? "")
        }
        return BreakNotesRecording(events: events, pageTopLevel: page, expectedTexts: object["expectedTexts"] as? [String] ?? [])
    }
}

@Suite("Break + Notes: the page's recorded reports replayed through the real writer (break-zoom-notes P-B2)", .serialized,
       .timeLimit(.minutes(1)))
@MainActor
struct BreakNotesReplayTests {

    /// `perm-<report>-<k>` → the id this run gave the k-th insert of that report; `w-<n>` (S15) → the id this run's whole-document
    /// write gave the n-th rewritten row.
    private func translate(_ json: String, _ permIds: [String: String]) -> String {
        guard let regex = try? NSRegularExpression(pattern: "perm-[0-9]+-[0-9]+|\\bw-[0-9]+\\b") else { return json }
        let out = NSMutableString(string: json)
        for match in regex.matches(in: json, range: NSRange(location: 0, length: out.length)).reversed() {
            guard let swiftId = permIds[out.substring(with: match.range)] else { continue }
            out.replaceCharacters(in: match.range, with: swiftId)
        }
        return out as String
    }

    /// The page block a scenario ended with, its id read as this run's row id.
    private struct PageEntry {
        let id: String
        let type: String
        let text: String
    }

    /// One recorded report: posted, waited for until it is decided, and each acknowledged insert's row id added to `permIds` as
    /// `perm-<report>-<k>`.
    private func replayReport(
        _ event: [String: Any], rig: ReplayRig, scenario: String, permIds: inout [String: String]
    ) async throws {
        let number = try #require(event["es"] as? Int)
        let changesObject = try #require(event["changes"])
        let raw = String(data: try JSONSerialization.data(withJSONObject: changesObject), encoding: .utf8) ?? "{}"
        let changes = try JSONDecoder().decode(BlockChanges.self, from: Data(translate(raw, permIds).utf8))
        rig.post(number, changes)
        #expect(await rig.waitUntil { rig.decided() >= number }, "\(scenario): report \(number) was never decided")
        // The acknowledgement (with the id mapping) is sent just after the decision; a rejected insert never gets one (bounded).
        _ = await rig.waitUntil(2) { changes.inserts.allSatisfy { rig.swiftIds[$0.tempId] != nil } }
        for (position, insert) in changes.inserts.enumerated() {
            if let swiftId = rig.swiftIds[insert.tempId] { permIds["perm-\(number)-\(position + 1)"] = swiftId }
        }
    }

    /// Feeds every recorded report in order (waiting for each to be decided) and applies each Notes push's row rewrite. Returns the
    /// `perm-<report>-<k>` → row id table.
    private func replay(
        _ recording: BreakNotesRecording, golden: BreakNotesGoldenFile, rig: ReplayRig, scenario: String
    ) async throws -> [String: String] {
        var permIds: [String: String] = [:]
        for event in recording.events {
            switch event["kind"] as? String {
            case "report":
                try await replayReport(event, rig: rig, scenario: scenario, permIds: &permIds)
            case "push":
                if (event["golden"] as? String) == "g2" { try rig.rewriteManagedRows(to: golden.renumbered) }
            case "wholeWrite":
                // S15: the idle backup's write, made once every earlier report has been applied; the page's re-tag names the new
                // rows `w-<n>` (headings keep their ids), matched here by alignment position.
                if let writer = rig.sync.writer {
                    _ = await writer.awaitSettled(through: writer.nextSequence - 1, timeout: 2)
                }
                let markdown = try #require(event["markdown"] as? String)
                let webIds = try #require(event["ids"] as? [String])
                let swiftIds = try rig.wholeDocumentWrite(markdown)
                #expect(swiftIds.count == webIds.count,
                        "\(scenario): the whole-document write left \(swiftIds.count) aligned rows, the page re-tagged \(webIds.count)")
                for (webId, swiftId) in zip(webIds, swiftIds) { permIds[webId] = swiftId }
            default:
                continue // the test's acknowledgements: this run's applier sends its own
            }
        }
        if let writer = rig.sync.writer {
            _ = await writer.awaitSettled(through: writer.nextSequence - 1, timeout: 2)
        }
        return permIds
    }

    /// The page's blocks as row ids, leaving out a blank paragraph whose row has an empty fragment or does not exist (it holds nothing).
    private func pageEntries(_ recording: BreakNotesRecording, permIds: [String: String], rig: ReplayRig, rows: [Block]) -> [PageEntry] {
        let rowById = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return recording.pageTopLevel.compactMap { block in
            let id = permIds[block.id] ?? rig.swiftIds[block.id] ?? block.id
            let blank = block.type == "paragraph" && block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let rowFragment = rowById[id]?.markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if blank && rowFragment.isEmpty { return nil }
            return PageEntry(id: id, type: block.type, text: block.text)
        }
    }

    /// "rows and page disagree at index i": the first place the saved rows (non-empty fragments, reopen order) and the page differ.
    private func firstDisagreement(rows: [Block], page: [PageEntry]) -> String? {
        let saved = rows.filter { !$0.markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for index in 0..<max(page.count, saved.count) {
            let row = index < saved.count ? saved[index] : nil
            let block = index < page.count ? page[index] : nil
            guard row?.id != block?.id else { continue }
            let rowText = row.map { "\($0.id) \"\($0.markdownFragment.prefix(50))\" notes=\($0.isNotes) bib=\($0.isBibliography)" }
            let pageText = block.map { "\($0.id) \($0.type) \"\($0.text.prefix(50))\"" }
            return "rows and page disagree at index \(index): rows=\(rowText ?? "none") page=\(pageText ?? "none")"
        }
        return nil
    }

    /// The rows saved as `<br />` (an empty line written by a whole-document save) that are on no page block. Their id is withheld at
    /// every load: the row's text is "<br />", so `alignmentPairs` says non-blank, while the page parses the line as a blank paragraph
    /// (`alignTopLevelIds`, "content: expected non-blank, actual blank"). The page then saves the line as a NEW empty row and this one
    /// is never deleted. `ghostRowsAreNone` reports them; `rowsEqualThePage` leaves them out so every other disagreement still shows.
    private func ghostLineRows(rows: [Block], page: [PageEntry]) -> [Block] {
        let pageIds = Set(page.map(\.id))
        return rows.filter {
            $0.markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines) == "<br />" && !pageIds.contains($0.id)
        }
    }

    /// One scenario replayed: the rows afterwards, the page's blocks as row ids, and the recording.
    private struct Replayed {
        let rows: [Block]
        let page: [PageEntry]
        let recording: BreakNotesRecording
    }

    /// Replays `scenario`. Nil (recorded as an issue) when a file is missing.
    private func run(_ scenario: String) async throws -> Replayed? {
        guard let golden = try? BreakNotesGolden.load() else {
            Issue.record("golden missing — run BreakNotesGoldenTests first (\(BreakNotesGolden.fileURL().path))")
            return nil
        }
        guard let recording = try? BreakNotesRecording.load(scenario) else {
            Issue.record("recording missing for \(scenario) — run the web test with FF_RECORD=1 (\(BreakNotesRecording.url(scenario).path))")
            return nil
        }
        let rig = try ReplayRig(golden: golden.loaded)
        let permIds = try await replay(recording, golden: golden, rig: rig, scenario: scenario)
        let rows = try rig.rows()
        return Replayed(rows: rows, page: pageEntries(recording, permIds: permIds, rig: rig, rows: rows), recording: recording)
    }

    @Test("the recorded reports leave the rows equal to the page (the ghost <br /> row is ghostRowsAreNone's subject)",
          arguments: ["S1", "S2", "S3", "S4", "S5", "S6", "S7", "S8", "S9", "S10", "S11", "S12", "S13", "S14", "S15", "S16"])
    func rowsEqualThePage(_ scenario: String) async throws {
        guard let replayed = try await run(scenario) else { return }
        let ghosts = Set(ghostLineRows(rows: replayed.rows, page: replayed.page).map(\.id))
        if let disagreement = firstDisagreement(rows: replayed.rows.filter { !ghosts.contains($0.id) }, page: replayed.page) {
            Issue.record("\(scenario): \(disagreement)")
        }
        let allText = replayed.rows.map { $0.markdownFragment + "\n" + $0.textContent }.joined(separator: "\n")
        for text in replayed.recording.expectedTexts {
            let needle = text.trimmingCharacters(in: .whitespaces)
            #expect(allText.contains(needle), "\(scenario): page text missing from rows: \(needle)")
        }
    }

    // The book's empty line saved as `<br />` (as a close or a mode switch saves a blank paragraph) must stay one row that the page
    // shows. Today the load withholds its id and the page saves the line again as a new empty row, so the `<br />` row is on no page
    // block and is never deleted (a Backspace that removes the line leaves it in the rows).
    @Test("the empty line saved as <br /> is one row the page shows, not a row on no page block")
    func ghostRowsAreNone() async throws {
        guard let replayed = try await run("S1") else { return }
        for ghost in ghostLineRows(rows: replayed.rows, page: replayed.page) {
            let message = "ghost row: \(ghost.id) \"<br />\" (sortOrder \(ghost.sortOrder)) is on no page block; the load withheld its id "
                + "(row text \"\(ghost.textContent)\" reads as non-blank, the page's empty paragraph is blank)"
            Issue.record(Comment(rawValue: message))
        }
    }
}
