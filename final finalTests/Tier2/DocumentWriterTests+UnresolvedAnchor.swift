//
//  DocumentWriterTests+UnresolvedAnchor.swift
//  final finalTests
//
//  break-zoom-notes plan v2 F1 (t-e983bc1f "§ card after Notes", t-c51215b8 "lost paragraph after a break"): a Rich Text insert whose
//  anchor has no row (an unresolved temp id, a real id deleted with no tombstone, a zoomed view's first block with nothing after it)
//  is placed by its following neighbour (`beforeBlockId`), else before the Notes/Bibliography heading, else inside the zoomed range;
//  never after Notes at the end of the book, never rejected. Every case goes through the writer (`DocumentWriter.applyEditorBatch`
//  with the Rich Text apply's `unanchoredPlacement`), on a book with Notes and Bibliography rows. With the placement removed, cases
//  1-3, 5, 6 and 8 land after Notes/Bibliography and case 4 is rejected.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import GRDB
import Testing
@testable import final_final

extension DocumentWriterTests {

    /// One row of a hand-built book.
    private struct UnresolvedAnchorRow {
        let id: String
        let type: BlockType
        let fragment: String
        let sort: Double
        var level: Int?
        var notes = false
        var bibliography = false
        var pseudo = false
    }

    /// A hand-built book's database, its project id and a writer on it.
    private struct UnresolvedAnchorBook {
        let db: ProjectDatabase
        let pid: String
        let writer: DocumentWriter
    }

    /// A writer on a database holding exactly `rows` (ids and sort numbers as given).
    private func unresolvedAnchorBook(_ rows: [UnresolvedAnchorRow]) throws -> UnresolvedAnchorBook {
        let db = try TestFixtureFactory.createTemporary(content: "# Placeholder")
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let blocks = rows.map { row in
            Block(
                id: row.id, projectId: pid, sortOrder: row.sort, blockType: row.type,
                textContent: row.type == .heading ? String(row.fragment.drop { $0 == "#" || $0 == " " }) : row.fragment,
                markdownFragment: row.fragment, headingLevel: row.level, isBibliography: row.bibliography, isNotes: row.notes,
                isPseudoSection: row.pseudo)
        }
        try db.dbWriter.write { database in
            _ = try Block.deleteAll(database)
            for var block in blocks { try block.insert(database) }
        }
        return UnresolvedAnchorBook(db: db, pid: pid, writer: DocumentWriter(database: db, projectId: pid))
    }

    /// Chapter 1 (1), A (2), B (3), Notes (10), its definition (11), Bibliography (20): the plan's book.
    private var notesBookRows: [UnresolvedAnchorRow] {
        [
            UnresolvedAnchorRow(id: "ch1", type: .heading, fragment: "# Chapter 1", sort: 1, level: 1),
            UnresolvedAnchorRow(id: "a", type: .paragraph, fragment: "A paragraph.", sort: 2),
            UnresolvedAnchorRow(id: "b", type: .paragraph, fragment: "B paragraph.", sort: 3),
            UnresolvedAnchorRow(id: "notes", type: .heading, fragment: "# Notes", sort: 10, level: 1, notes: true),
            UnresolvedAnchorRow(id: "def", type: .paragraph, fragment: "[^1]: The note.", sort: 11, notes: true),
            UnresolvedAnchorRow(id: "bib", type: .heading, fragment: "# Bibliography", sort: 20, level: 1, bibliography: true)
        ]
    }

    private func insert(_ tempId: String, after: String?, before: String? = nil, text: String? = nil) -> BlockInsert {
        let body = text ?? "Typed into \(tempId)."
        return BlockInsert(tempId: tempId, blockType: "paragraph", textContent: body, markdownFragment: body, headingLevel: nil,
                           afterBlockId: after, atDocumentStart: nil, beforeBlockId: before)
    }

    /// The row the writer made for `tempId` in `result`, read from the database.
    private func insertedRow(_ result: WriterApplyOutcome, _ tempId: String, _ db: ProjectDatabase) throws -> Block? {
        guard case .applied(let applied) = result, let id = applied.idMapping[tempId] else { return nil }
        return try TestFixtureFactory.fetchBlocks(from: db).first { $0.id == id }
    }

    private func sortOf(_ id: String, _ db: ProjectDatabase) throws -> Double {
        try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.id == id }).sortOrder
    }

    // (1)
    @Test("F1 (1): an insert after a temp id that never got a row goes directly before its neighbour")
    func unresolvedTempAnchor_placedByNeighbour() async throws {
        let book = try unresolvedAnchorBook(notesBookRows)
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        let result = await writer.applyEditorBatch(
            1, BlockChanges(inserts: [insert("temp-f1-1", after: "temp-ghost", before: "b")]), stamp: try stamp(db, pid, 1),
            renumberSortOrdersIfCrowded: true, unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement())
        let row = try #require(try insertedRow(result, "temp-f1-1", db), "the insert made no row: \(result)")
        let a = try sortOf("a", db), b = try sortOf("b", db)
        #expect(row.sortOrder > a && row.sortOrder < b,
                "unresolved-anchor insert not placed by its neighbour: sortOrder \(row.sortOrder), A \(a), B \(b)")
        #expect(!row.isNotes && !row.isBibliography)
    }

    // (2)
    @Test("F1 (2): an insert after a temp id that never got a row, with no neighbour, goes before the Notes heading")
    func unresolvedTempAnchor_noNeighbour_beforeNotes() async throws {
        let book = try unresolvedAnchorBook(notesBookRows)
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        let result = await writer.applyEditorBatch(
            1, BlockChanges(inserts: [insert("temp-f1-2", after: "temp-ghost")]), stamp: try stamp(db, pid, 1),
            renumberSortOrdersIfCrowded: true, unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement())
        let row = try #require(try insertedRow(result, "temp-f1-2", db), "the insert made no row: \(result)")
        let b = try sortOf("b", db), notes = try sortOf("notes", db)
        #expect(row.sortOrder > b && row.sortOrder < notes,
                "unresolved-anchor insert landed after Notes/Bibliography: sortOrder \(row.sortOrder), B \(b), Notes \(notes)")
        #expect(!row.isNotes && !row.isBibliography)
    }

    // (3)
    // The release path is W10's (DocumentWriterTests.heldOps_releasedUnresolvedWhenOrphaned): seq 1 is reserved and never fetched, so
    // it goes late and seq 2's insert, anchored on a temp id nobody mints, is HELD; seq 1 then settles without applying, nothing can
    // mint the anchor any more, and the async `releaseDueHolds()` job releases the insert unresolved (`.orphansReleased(<count>,
    // inline: false)`: the first value is the NUMBER of ops released, one here, not a sequence number). Every wait is bounded, so a
    // broken build fails with a message instead of the suite's time limit.
    @Test("F1 (3): a held insert released unresolved (its late sequence never minted the anchor) goes directly before its neighbour")
    func heldInsertReleasedUnresolved_placedByNeighbour() async throws {
        let book = try unresolvedAnchorBook(notesBookRows)
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        writer.testLateAfterSeconds = 0.2
        let expired1 = WriterEventSignal(matching: { if case .expired(1) = $0 { return true }; return false })
        let orphansReleased = WriterEventSignal(matching: {
            if case .orphansReleased(let count, inline: false) = $0 { return count >= 1 }; return false
        })
        writer.testEventHandler = { event in
            expired1.note(event)
            orphansReleased.note(event)
        }
        let ticket1 = writer.reserve()
        let ticket2 = writer.reserve()
        ticket2.noteFetched()
        let stamp2 = try stamp(db, pid, 2)
        let cycle2 = Task { () -> WriterApplyOutcome in
            guard await ticket2.waitForTurn() == .go else { return .refused(.skipped) }
            return await writer.applyEditorBatch(
                2, BlockChanges(inserts: [self.insert("temp-f1-3", after: "temp-f1-never", before: "b")]), stamp: stamp2,
                renumberSortOrdersIfCrowded: true, unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement())
        }
        let expired = await Self.boundedWait(seconds: 5) { await expired1.wait() }
        try #require(expired, "premise: seq 1 never went late within 5 s")
        let applied2 = await Self.boundedWait(seconds: 5) { _ = await cycle2.value }
        try #require(applied2, "premise: seq 2 never applied within 5 s")
        #expect(writer.testHeldCount == 1, "premise: the insert is held on its unminted anchor")

        ticket1.settleIfOpen(.discarded(.generationChanged("postFetch")))
        let released = await Self.boundedWait(seconds: 5) { await orphansReleased.wait() }
        try #require(released, "the held insert was not released within 5 s (held count \(writer.testHeldCount))")

        let row = try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.textContent == "Typed into temp-f1-3." },
                               "the released insert made no row")
        let a = try sortOf("a", db), b = try sortOf("b", db)
        #expect(row.sortOrder > a && row.sortOrder < b,
                "unresolved-anchor insert not placed by its neighbour (held release): sortOrder \(row.sortOrder), A \(a), B \(b)")
    }

    /// Runs `body` and answers true when it finished within `seconds`, false otherwise (the body is then left running: a
    /// `WriterEventSignal` wait cannot be cancelled). Keeps a hang from turning into the suite's one-minute time limit.
    private static func boundedWait(seconds: Double, _ body: @escaping @Sendable () async -> Void) async -> Bool {
        let gate = BoundedWaitGate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            gate.set(continuation)
            Task {
                await body()
                gate.finish(true)
            }
            Task {
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                gate.finish(false)
            }
        }
    }

    // (4)
    @Test("F1 (4): an insert whose real anchor was deleted with no tombstone is placed by its neighbour, not rejected")
    func deletedRealAnchorNoTombstone_placedByNeighbour() async throws {
        let book = try unresolvedAnchorBook(notesBookRows)
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        let result = await writer.applyEditorBatch(
            1, BlockChanges(inserts: [insert("temp-f1-4", after: "gone-real-id", before: "b")]), stamp: try stamp(db, pid, 1),
            renumberSortOrdersIfCrowded: true, unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement())
        guard case .applied(let applied) = result else {
            Issue.record("expected the batch to apply, got \(result)")
            return
        }
        #expect(applied.rejectedStaleAnchorInserts.isEmpty,
                "insert rejected although it had a neighbour: \(applied.rejectedStaleAnchorInserts)")
        let row = try #require(try insertedRow(result, "temp-f1-4", db), "insert rejected although it had a neighbour")
        let a = try sortOf("a", db), b = try sortOf("b", db)
        #expect(row.sortOrder > a && row.sortOrder < b,
                "unresolved-anchor insert not placed by its neighbour: sortOrder \(row.sortOrder), A \(a), B \(b)")
    }

    // (5)
    @Test("F1 (5): on a damaged book (a Bibliography heading mid-book, a break row after Notes) the fallback is before the Notes heading")
    func damagedBook_fallbackBeforeNotes() async throws {
        let book = try unresolvedAnchorBook([
            UnresolvedAnchorRow(id: "ch1", type: .heading, fragment: "# Chapter 1", sort: 1, level: 1),
            UnresolvedAnchorRow(id: "a", type: .paragraph, fragment: "A paragraph.", sort: 2),
            UnresolvedAnchorRow(id: "bibMid", type: .heading, fragment: "# Bibliography", sort: 3, level: 1, bibliography: true),
            UnresolvedAnchorRow(id: "ch2", type: .heading, fragment: "# Chapter 2", sort: 4, level: 1),
            UnresolvedAnchorRow(id: "b", type: .paragraph, fragment: "B paragraph.", sort: 5),
            UnresolvedAnchorRow(id: "notes", type: .heading, fragment: "# Notes", sort: 10, level: 1, notes: true),
            UnresolvedAnchorRow(id: "def", type: .paragraph, fragment: "[^1]: The note.", sort: 11, notes: true),
            UnresolvedAnchorRow(id: "brk", type: .sectionBreak, fragment: "<!-- ::break:: -->", sort: 12, pseudo: true)
        ])
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        let result = await writer.applyEditorBatch(
            1, BlockChanges(inserts: [insert("temp-f1-5", after: "temp-ghost")]), stamp: try stamp(db, pid, 1),
            renumberSortOrdersIfCrowded: true, unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement())
        let row = try #require(try insertedRow(result, "temp-f1-5", db), "the insert made no row: \(result)")
        let b = try sortOf("b", db), notes = try sortOf("notes", db)
        #expect(row.sortOrder > b && row.sortOrder < notes,
                "unresolved-anchor insert landed after Notes/Bibliography: sortOrder \(row.sortOrder), B \(b), Notes \(notes)")
    }

    // (6)
    @Test("F1 (6): zoomed, the fallback stays inside the zoomed range, below its end")
    func zoomed_fallbackInsideRange() async throws {
        let book = try unresolvedAnchorBook([
            UnresolvedAnchorRow(id: "ch1", type: .heading, fragment: "# Chapter 1", sort: 1, level: 1),
            UnresolvedAnchorRow(id: "a", type: .paragraph, fragment: "A paragraph.", sort: 2),
            UnresolvedAnchorRow(id: "b", type: .paragraph, fragment: "B paragraph.", sort: 3),
            UnresolvedAnchorRow(id: "ch2", type: .heading, fragment: "# Chapter 2", sort: 4, level: 1),
            UnresolvedAnchorRow(id: "c", type: .paragraph, fragment: "C paragraph.", sort: 5),
            UnresolvedAnchorRow(id: "notes", type: .heading, fragment: "# Notes", sort: 10, level: 1, notes: true),
            UnresolvedAnchorRow(id: "def", type: .paragraph, fragment: "[^1]: The note.", sort: 11, notes: true),
            UnresolvedAnchorRow(id: "bib", type: .heading, fragment: "# Bibliography", sort: 20, level: 1, bibliography: true)
        ])
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        let result = await writer.applyEditorBatch(
            1, BlockChanges(inserts: [insert("temp-f1-6", after: "temp-ghost")]), stamp: try stamp(db, pid, 1),
            renumberSortOrdersIfCrowded: true, unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement(zoomRange: (start: 1, end: 4)))
        let row = try #require(try insertedRow(result, "temp-f1-6", db), "the insert made no row: \(result)")
        let ch1 = try sortOf("ch1", db), ch2 = try sortOf("ch2", db)
        #expect(row.sortOrder > ch1 && row.sortOrder < ch2,
                "unresolved-anchor insert landed after Notes/Bibliography (zoomed): sortOrder \(row.sortOrder), range [\(ch1), \(ch2))")
    }

    // (7) Review fix 3 (review-verdict.md, #5/#26): before the fix this case expected the insert placed between the two Notes
    // definitions and flagged Notes. The verdict changes that on purpose: a neighbour that is not a body row (Notes, Bibliography, or
    // at/after the first managed heading) is never used, so a body insert whose stale page named a Notes definition takes the
    // Notes-safe fallback: before the Notes heading, not Notes.
    @Test("F1 (7) / review fix 3: an insert whose neighbour is a Notes definition takes the fallback before the Notes heading")
    func neighbourIsNotesDefinition_takesFallbackBeforeNotes() async throws {
        let book = try unresolvedAnchorBook([
            UnresolvedAnchorRow(id: "ch1", type: .heading, fragment: "# Chapter 1", sort: 1, level: 1),
            UnresolvedAnchorRow(id: "a", type: .paragraph, fragment: "A paragraph.", sort: 2),
            UnresolvedAnchorRow(id: "notes", type: .heading, fragment: "# Notes", sort: 10, level: 1, notes: true),
            UnresolvedAnchorRow(id: "def1", type: .paragraph, fragment: "[^1]: The first note.", sort: 11, notes: true),
            UnresolvedAnchorRow(id: "def2", type: .paragraph, fragment: "[^2]: The second note.", sort: 12, notes: true),
            UnresolvedAnchorRow(id: "bib", type: .heading, fragment: "# Bibliography", sort: 20, level: 1, bibliography: true)
        ])
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        let result = await writer.applyEditorBatch(
            1, BlockChanges(inserts: [insert("temp-f1-7", after: "temp-ghost", before: "def2", text: "A body paragraph.")]),
            stamp: try stamp(db, pid, 1), renumberSortOrdersIfCrowded: true, unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement())
        let row = try #require(try insertedRow(result, "temp-f1-7", db), "the insert made no row: \(result)")
        let a = try sortOf("a", db), notes = try sortOf("notes", db)
        #expect(row.sortOrder > a && row.sortOrder < notes,
                "a body insert anchored on a Notes definition landed after the Notes heading: sortOrder \(row.sortOrder), Notes \(notes)")
        #expect(!row.isNotes, "a body insert placed by the fallback must not be Notes")
    }

    // Review fix 4: zoomed, with no body row inside the range, the fallback lands directly before the zoomed heading (below the
    // range's start) and the writer reports it as the zoom's opener, so `widenZoomedBlockRange` keeps it inside the zoom.
    @Test("review fix 4: a zoomed fallback placed before the zoomed heading is reported as the zoom's opener")
    func zoomedFallbackBeforeHeading_reportedAsOpener() async throws {
        let book = try unresolvedAnchorBook(notesBookRows)
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        let notes = try sortOf("notes", db)
        let result = await writer.applyEditorBatch(
            1, BlockChanges(inserts: [insert("temp-f1-z", after: "temp-ghost")]), stamp: try stamp(db, pid, 1),
            renumberSortOrdersIfCrowded: true,
            unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement(zoomRange: (start: notes, end: notes + 2)))
        guard case .applied(let applied) = result else {
            Issue.record("expected the batch to apply, got \(result)")
            return
        }
        #expect(applied.zoomOpenerInsertIds == ["temp-f1-z"], "the fallback before the zoomed heading was not reported as the zoom's opener")
        let row = try #require(try insertedRow(result, "temp-f1-z", db))
        #expect(row.sortOrder < notes, "premise: the fallback landed directly before the zoomed heading")
    }

    // (8)
    @Test("F1 (8): sixty unanchored inserts into one gap all land in it, in order, with distinct positions")
    func sixtyUnanchoredInsertsInOneGap_distinctAndInOrder() async throws {
        let book = try unresolvedAnchorBook(notesBookRows)
        let (db, pid, writer) = (book.db, book.pid, book.writer)
        let inserts = (1...60).map { insert("temp-f1-8-\($0)", after: "temp-ghost-\($0)", before: "b") }
        let result = await writer.applyEditorBatch(
            1, BlockChanges(inserts: inserts), stamp: try stamp(db, pid, 1),
            renumberSortOrdersIfCrowded: true, unanchoredPlacement: ProjectDatabase.UnanchoredInsertPlacement())
        guard case .applied(let applied) = result else {
            Issue.record("expected the batch to apply, got \(result)")
            return
        }
        let rows = try TestFixtureFactory.fetchBlocks(from: db)
        let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let placed = try (1...60).map { index in
            try #require(applied.idMapping["temp-f1-8-\(index)"].flatMap { byId[$0] }, "insert \(index) made no row")
        }
        let a = try sortOf("a", db), b = try sortOf("b", db)
        let orders = placed.map(\.sortOrder)
        #expect(Set(orders).count == 60, "two inserts share a position: \(orders)")
        #expect(orders.allSatisfy { $0 > a && $0 < b },
                "unresolved-anchor insert not placed by its neighbour: positions \(orders), A \(a), B \(b)")
        #expect(orders == orders.sorted(), "the inserts are not in the order they were typed: \(orders)")
    }
}

/// Resumes `boundedWait`'s continuation exactly once: with true when the body finished, false when the time ran out first.
private final class BoundedWaitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var done = false

    func set(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    func finish(_ value: Bool) {
        let pending: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard !done else { return nil }
            done = true
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(returning: value)
    }
}
