//
//  ZoomedReplaceGluedHeadingTests.swift
//  final finalTests
//
//  Tier 1: Silent Killers (t-9d78789e). The zoomed route of the same guard as BlockParserHeadingInterruptionTests' whole-document test.
//
//  The old splitter saved a line typed straight under a heading (`## Sub` then `Text`) as ONE heading row: text `Sub\nText`, fragment
//  `## Sub\nText`. The splitter now ends a heading at its own line, so a re-parse of the same text gives the heading `Sub` and a paragraph
//  `Text`. A zoomed Markdown save (`ProjectDatabase.replaceBlocksInRange`) matches the stored headings to the parsed ones by title, and must
//  match the stored glued row by the FIRST line of its text (`ProjectDatabase.headingTitleKey`), or the heading loses its id, status, tags and
//  word goal at the first save after the upgrade. Three places in the zoomed route compare a stored title with a parsed one:
//
//    A. `buildHeadingQueues` (the title queue): a stored glued heading is popped by its parsed heading.
//    B. `resolveAnchorHeading`, check (b): the zoom root is still present elsewhere among the parsed blocks (the user typed a heading above
//       it), so the anchor must NOT bind to the first heading and steal the root's identity.
//    C. `resolveAnchorHeading`, check (c): the zoom root was deleted and a deeper stored heading is revealed first, so the anchor must NOT
//       bind to it and steal its identity.
//
//  Every expected id and field below is worked out by hand from the rule "a heading keeps the id and the section fields of the stored
//  heading whose first line is its own title", never copied from what the code printed.
//
//  Break patches (each: one hunk in `Database+BlocksReplace+Preservation.swift`):
//    A. in `buildHeadingQueues` key `existingHeadingsByTitle` by `block.textContent` instead of `headingTitleKey(block.textContent)`.
//       FAILS test A: "the heading lost its id".
//    B. in `resolveAnchorHeading` compare `anchorBlock.textContent` instead of `headingTitleKey(anchorBlock.textContent)` (the `anchorTitle` line).
//       FAILS test B: "the real root lost its id".
//    C. in `resolveAnchorHeading` compare `other.textContent` instead of `headingTitleKey(other.textContent)` in `collidesWithOtherHeading`.
//       FAILS test C: "the revealed heading lost its id".
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import GRDB
import Testing
@testable import final_final

@Suite("Zoomed replace: a heading row with a body line glued under it keeps its id and fields — Tier 1 (t-9d78789e)", .serialized)
struct ZoomedReplaceGluedHeadingTests {

    // MARK: - Builders

    /// The row the OLD splitter wrote for `## Sub` with `Text` typed straight under it, carrying section fields.
    private static func gluedSub(id: String = "sub", at sort: Double) -> Block {
        Block(
            id: id, projectId: "p", sortOrder: sort, blockType: .heading, textContent: "Sub\nText", markdownFragment: "## Sub\nText",
            headingLevel: 2, status: .review, tags: ["x"], wordGoal: 500, goalType: .min)
    }

    /// A fresh database holding exactly `blocks` (inserted directly, so no earlier parse decides an id).
    private func makeDatabase(_ blocks: [Block]) throws -> (db: ProjectDatabase, pid: String) {
        let db = try TestFixtureFactory.createTemporary(content: "# Seed")
        let pid = try TestFixtureFactory.getProjectId(from: db)
        try db.dbWriter.write { database in
            try Block.filter(Block.Columns.projectId == pid).deleteAll(database)
            for var block in blocks {
                block.projectId = pid
                try block.insert(database)
            }
        }
        return (db, pid)
    }

    private func describe(_ blocks: [Block]) -> String {
        blocks.map { "\($0.id):\($0.blockType.rawValue):\($0.markdownFragment.debugDescription)" }.joined(separator: " | ")
    }

    // MARK: - A. the title queue

    @Test("A. a zoomed save keeps the id and fields of a stored heading row that has a body line glued under it")
    func gluedHeadingRowKeepsItsIdThroughAZoomedSave() throws {
        let (db, pid) = try makeDatabase([
            Block(
                id: "root", projectId: "p", sortOrder: 1, blockType: .heading, textContent: "Root", markdownFragment: "# Root", headingLevel: 1),
            Self.gluedSub(at: 2)
        ])
        let parsed = BlockParser.parse(markdown: "# Root\n\n## Sub\n\nText", projectId: pid)
        try #require(
            parsed.map(\.blockType) == [.heading, .heading, .paragraph], "premise: the parse is heading, heading, paragraph: \(describe(parsed))")

        try db.replaceBlocksInRange(parsed, for: pid, startSortOrder: 1, endSortOrder: nil)

        let after = try TestFixtureFactory.fetchBlocks(from: db)
        let sub = try #require(
            after.first { $0.blockType == .heading && $0.headingLevel == 2 }, "no ## heading after the save: \(describe(after))")
        #expect(sub.id == "sub", "the heading lost its id: \(sub.id)")
        #expect(
            sub.status == .review && sub.tags == ["x"] && sub.wordGoal == 500 && sub.goalType == .min,
            "the heading lost its status, tags or goal")
        #expect(sub.markdownFragment == "## Sub" && sub.textContent == "Sub", "the row is not healed: \(describe([sub]))")
        #expect(
            after.filter { $0.blockType == .paragraph }.map(\.markdownFragment) == ["Text"],
            "the body line is not one paragraph row: \(describe(after))")
        #expect(after.first { $0.id == "root" }?.markdownFragment == "# Root")
    }

    // MARK: - B. the anchor: the real root is still there, pushed down by a new heading above it

    @Test("B. a zoom root that is a glued heading row, still present below a newly typed heading, keeps its id; the new heading does not take it")
    func gluedAnchorStillPresentElsewhereIsNotStolen() throws {
        let (db, pid) = try makeDatabase([Self.gluedSub(at: 1)])
        // The user typed `## New` above the zoomed root within one debounce window: the first parsed heading is `New`, the root is second.
        let parsed = BlockParser.parse(markdown: "## New\n\n## Sub\n\nText", projectId: pid)
        try #require(parsed.map(\.blockType) == [.heading, .heading, .paragraph], "premise: \(describe(parsed))")

        try db.replaceBlocksInRange(parsed, for: pid, startSortOrder: 1, endSortOrder: nil, anchorHeadingId: "sub")

        let after = try TestFixtureFactory.fetchBlocks(from: db)
        let sub = try #require(after.first { $0.textContent == "Sub" }, "no heading titled Sub after the save: \(describe(after))")
        let new = try #require(after.first { $0.textContent == "New" }, "no heading titled New after the save: \(describe(after))")
        #expect(sub.id == "sub", "the real root lost its id: \(sub.id)")
        #expect(sub.status == .review && sub.tags == ["x"] && sub.wordGoal == 500, "the real root lost its status, tags or goal")
        #expect(new.id != "sub", "the new heading took the real root's id")
        #expect(new.status != .review && new.tags != ["x"] && new.wordGoal != 500, "the new heading took the real root's status, tags or goal")
    }

    // MARK: - C. the anchor: the root was deleted and a deeper glued heading is revealed first

    @Test("C. when the zoom root is deleted and a deeper glued heading row comes first, that heading keeps its own id, not the root's")
    func gluedHeadingRevealedByADeletedRootKeepsItsOwnId() throws {
        let (db, pid) = try makeDatabase([
            Block(
                id: "root", projectId: "p", sortOrder: 1, blockType: .heading, textContent: "Root", markdownFragment: "# Root", headingLevel: 1,
                status: .writing, tags: ["r"], wordGoal: 100),
            Self.gluedSub(at: 2)
        ])
        // The user deleted the `# Root` line: the first parsed heading is `## Sub`, which is deeper than the root and has the title of a
        // stored heading that is not the root.
        let parsed = BlockParser.parse(markdown: "## Sub\n\nText", projectId: pid)
        try #require(parsed.map(\.blockType) == [.heading, .paragraph], "premise: \(describe(parsed))")

        try db.replaceBlocksInRange(parsed, for: pid, startSortOrder: 1, endSortOrder: nil, anchorHeadingId: "root")

        let after = try TestFixtureFactory.fetchBlocks(from: db)
        let sub = try #require(after.first { $0.blockType == .heading }, "no heading after the save: \(describe(after))")
        #expect(sub.id == "sub", "the revealed heading lost its id: \(sub.id)")
        #expect(
            sub.status == .review && sub.tags == ["x"] && sub.wordGoal == 500,
            "the revealed heading took the root's status, tags or goal, or lost its own")
    }
}
