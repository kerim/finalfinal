//
//  CommittedDerivedStateTests.swift
//  final finalTests
//
//  Tier 1 (t-94369a83 Phase 4b slice 2b; the second real-app bug, VM test testRedoStraightAfterQuickUndo_book6): the two services that
//  write the document's derived parts remember what they last wrote and skip a resync that would write the same thing
//  (`FootnoteSyncService.lastRenumberedHash`, `BibliographySyncService.lastGeneratedHash`). A quick undo puts the pre-delete Notes and
//  Bibliography rows back without telling them, so the next resync (the redo's) looked "unchanged" and was skipped. The fix: the quick
//  undo and redo make them forget (`forgetCommittedNotesState`, `forgetCommittedBibliographyState`).
//    - U-Q47   (sw79)  the footnote service performs the same references again after it has forgotten what it committed
//    - U-Q47b  (sw80)  the same for the bibliography service
//  The whole flow (delete, quick undo, quick redo) is in Tier2/QuickUndoCommittedStateTests.swift.
//

import Foundation
import GRDB
import Testing
@testable import final_final

@Suite("Quick undo: the services forget what they last wrote (Tier 1)", .serialized)
@MainActor
struct CommittedDerivedStateTests {

    // MARK: - U-Q47: footnotes

    // t-e5a271c1 (fix A1): the guard skips a resync only when nothing needs renumbering AND the references equal the committed ones. The
    // original form of this test used references that DID need a renumber (1, 41, 42: 42 renumbers to 2); since fix A1 those always perform,
    // with or without a forget, so they no longer show what the forget is for. The same flow is kept with references that need no renumber
    // (1, 2, in order), observed through the Notes rows instead of the renumber notification.
    @Test("U-Q47 (VM bug): after forgetCommittedNotesState the same in-order references perform again, and write the Notes")
    func testForgetCommittedNotesStateLetsTheSameRefsPerformAgain() async throws {
        let text = """
        # Chapter

        Alpha[^1] beta[^2] gamma[^3].

        # Notes

        [^1]: One.

        [^2]: Two.

        [^3]: Three.
        """
        let db = try TestFixtureFactory.createTemporary(content: text)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let service = FootnoteSyncService()
        service.configure(database: db, projectId: pid)
        func noteLabels() throws -> [String] {
            try db.fetchBlocks(projectId: pid)
                .filter { $0.isNotes && $0.blockType != .heading }
                .sorted { $0.sortOrder < $1.sortOrder }
                .compactMap { $0.markdownFragment.hasPrefix("[^") ? String($0.markdownFragment.prefix { $0 != "]" }.dropFirst(2)) : nil }
        }
        #expect(try noteLabels() == ["1", "2", "3"], "set-up: the table starts with three definitions")

        // The third reference was deleted: 1 and 2 remain, in order, so nothing renumbers and the write only drops row 3.
        await service.resyncNow(footnoteRefs: ["1", "2"], projectId: pid, fullContent: text)
        #expect(try noteLabels() == ["1", "2"], "precondition: the first resync is performed and drops the third definition")

        // What the quick undo does: the pre-delete rows come back without the service being told.
        try db.write { database in
            try FootnoteSyncService.reconcileNotesBlocks(db: database, projectId: pid, targetRefs: ["1", "2", "3"])
        }
        #expect(try noteLabels() == ["1", "2", "3"], "precondition: the table holds the third definition again")
        await service.resyncNow(footnoteRefs: ["1", "2"], projectId: pid, fullContent: text)
        #expect(try noteLabels() == ["1", "2", "3"], "precondition: the same references again are skipped as already written")

        service.forgetCommittedNotesState()   // what the quick undo does: the table is not what this service last wrote
        await service.resyncNow(footnoteRefs: ["1", "2"], projectId: pid, fullContent: text)

        let afterForget = try noteLabels()
        #expect(
            afterForget == ["1", "2"],
            "expected the write applied and the third definition dropped again after forgetCommittedNotesState, got \(afterForget)")
    }

    // MARK: - U-Q47b: bibliography

    private func bibliographyText(_ db: ProjectDatabase) throws -> String {
        try TestFixtureFactory.fetchBlocks(from: db).filter { $0.isBibliography && $0.blockType != .heading }
            .map(\.markdownFragment).joined(separator: "\n")
    }

    /// Replaces the text of every Bibliography entry row: the table changed behind the service's back (what a restored pre-delete
    /// table is to it). A plain (non-async) function on purpose: inside an `async` test `dbWriter.write` resolves to GRDB's async overload.
    private func overwriteBibliographyEntries(_ db: ProjectDatabase, with text: String) throws {
        _ = try db.dbWriter.write { database in
            let ids = try Block.filter(Block.Columns.isBibliography == true).fetchAll(database)
                .filter { $0.blockType != .heading }.map(\.id)
            try Block.filter(keys: ids).updateAll(
                database, Block.Columns.textContent.set(to: text), Block.Columns.markdownFragment.set(to: text))
        }
    }

    @Test("U-Q47b (VM bug): after forgetCommittedBibliographyState the same citekeys write the bibliography again")
    func testForgetCommittedBibliographyStateLetsTheSameCitekeysWriteAgain() async throws {
        let db = try TestFixtureFactory.createTemporary(content: "# One\n\nCiting [@forgetalpha2026].")
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let itemJSON = """
        {"id":"forgetalpha2026","type":"book","title":"Forget Alpha","author":[{"family":"Forgetquill","given":"Ann"}],\
        "issued":{"date-parts":[[2020]]}}
        """
        ZoteroService.shared.isConnected = true
        ZoteroService.shared.loadItem(try JSONDecoder().decode(CSLItem.self, from: Data(itemJSON.utf8)))
        defer {
            ZoteroService.shared.isConnected = false
            ZoteroService.shared.clearCache()
        }
        let service = BibliographySyncService()
        service.configure(database: db, projectId: pid)

        await service.resyncNow(citekeys: ["forgetalpha2026"], projectId: pid)
        #expect(try bibliographyText(db).contains("Forgetquill"), "precondition: the first resync writes the entry")
        try overwriteBibliographyEntries(db, with: "STALE-TABLE")
        await service.resyncNow(citekeys: ["forgetalpha2026"], projectId: pid)
        #expect(try bibliographyText(db).contains("STALE-TABLE"), "precondition: the same content again is skipped as already written")

        service.forgetCommittedBibliographyState()   // what the quick undo does: the table is not what this service last wrote
        await service.resyncNow(citekeys: ["forgetalpha2026"], projectId: pid)

        let text = try bibliographyText(db)
        #expect(
            text.contains("Forgetquill") && !text.contains("STALE-TABLE"),
            "expected the bibliography written again after forgetCommittedBibliographyState, got the table the service had skipped")
    }
}
