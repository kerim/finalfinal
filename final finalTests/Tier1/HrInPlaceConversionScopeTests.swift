//
//  HrInPlaceConversionScopeTests.swift
//  final finalTests
//
//  Tier 1: Silent Killers
//
//  Regression coverage for the acceptance-judge "Concern 2" review of the
//  paragraph→horizontal_rule in-place conversion branch added to
//  Database+Blocks.swift's applyBlockChangesFromEditor (see the branch's own
//  doc comment for the full scope analysis this file proves empirically):
//
//  1. The branch must fire ONLY for paragraph-typed source blocks. A
//     non-paragraph block (e.g. a code_block) must never be reclassified as
//     horizontal_rule, even in the adversarial case where its markdownFragment
//     field literally equals "---" bare (not just the realistic case, where
//     code_block fragments are always fence-wrapped and could never produce
//     a bare "---" through normal serialization — this test proves the
//     explicit `blockType == .paragraph` guard itself, not just that it's
//     redundant with fence-wrapping).
//  2. All three CommonMark thematic-break characters are handled the same
//     way as BlockParser.swift's own detector (`^[-*_]{3,}$`) — not a
//     narrower "---"-only pattern.
//  3. Escape handling matches BlockParser.swift's own detector: a leading
//     backslash never matches the anchored pattern, so literal escaped
//     dashes are never misread as a rule — same behavior on both sides.
//

import Testing
import Foundation
@testable import final_final

@Suite("Horizontal Rule In-Place Conversion Scope — Tier 1: Silent Killers")
struct HrInPlaceConversionScopeTests {

    @Test("A code_block whose markdownFragment is literally '---' is NOT reclassified as horizontal_rule")
    func codeBlockWithBareDashesFragmentIsNotReclassified() throws {
        let content = """
        # Doc

        ```
        placeholder
        ```
        """

        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let blocksBefore = try TestFixtureFactory.fetchBlocks(from: db)
        let codeBlock = try #require(blocksBefore.first { $0.blockType == .codeBlock })

        // Adversarial: markdownFragment is bare "---" (no code fence wrapper) —
        // proves the explicit `blockType == .paragraph` guard itself blocks
        // this, not merely that a real code_block's fragment happens to be
        // fence-wrapped by nodeToMarkdownFragment in normal operation.
        let changes = BlockChanges(
            updates: [
                BlockUpdate(id: codeBlock.id, textContent: "---", markdownFragment: "---", headingLevel: nil)
            ]
        )
        _ = try db.applyBlockChangesFromEditor(changes, for: pid)

        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: db)
        let updatedBlock = try #require(blocksAfter.first { $0.id == codeBlock.id })

        #expect(updatedBlock.blockType == .codeBlock,
                "a code_block must never be reclassified as horizontal_rule regardless of its markdownFragment content")
        #expect(!blocksAfter.contains { $0.blockType == .horizontalRule },
                "no horizontal_rule block should exist after this update")
    }

    @Test("A paragraph updated to '***' converts to horizontal_rule (asterisk form)")
    func paragraphWithAsterisksConvertsToHorizontalRule() throws {
        let content = """
        # Doc

        Placeholder paragraph.
        """

        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let blocksBefore = try TestFixtureFactory.fetchBlocks(from: db)
        let paragraph = try #require(blocksBefore.first { $0.textContent == "Placeholder paragraph." })

        let changes = BlockChanges(
            updates: [
                BlockUpdate(id: paragraph.id, textContent: "***", markdownFragment: "***", headingLevel: nil)
            ]
        )
        _ = try db.applyBlockChangesFromEditor(changes, for: pid)

        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: db)
        let updatedBlock = try #require(blocksAfter.first { $0.id == paragraph.id })
        #expect(updatedBlock.blockType == .horizontalRule)
    }

    @Test("A paragraph updated to '___' converts to horizontal_rule (underscore form)")
    func paragraphWithUnderscoresConvertsToHorizontalRule() throws {
        let content = """
        # Doc

        Placeholder paragraph.
        """

        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let blocksBefore = try TestFixtureFactory.fetchBlocks(from: db)
        let paragraph = try #require(blocksBefore.first { $0.textContent == "Placeholder paragraph." })

        let changes = BlockChanges(
            updates: [
                BlockUpdate(id: paragraph.id, textContent: "___", markdownFragment: "___", headingLevel: nil)
            ]
        )
        _ = try db.applyBlockChangesFromEditor(changes, for: pid)

        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: db)
        let updatedBlock = try #require(blocksAfter.first { $0.id == paragraph.id })
        #expect(updatedBlock.blockType == .horizontalRule)
    }

    @Test("A paragraph updated to an escaped '\\\\---' is NOT reclassified as horizontal_rule")
    func paragraphWithEscapedDashesIsNotReclassified() throws {
        let content = """
        # Doc

        Placeholder paragraph.
        """

        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let blocksBefore = try TestFixtureFactory.fetchBlocks(from: db)
        let paragraph = try #require(blocksBefore.first { $0.textContent == "Placeholder paragraph." })

        // A leading backslash (as BlockParser.swift's own thematic-break
        // detector also requires implicitly via its anchored regex) must
        // never match — same escape semantics on both sides, not invented
        // fresh here.
        let changes = BlockChanges(
            updates: [
                BlockUpdate(id: paragraph.id, textContent: "\\---", markdownFragment: "\\---", headingLevel: nil)
            ]
        )
        _ = try db.applyBlockChangesFromEditor(changes, for: pid)

        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: db)
        let updatedBlock = try #require(blocksAfter.first { $0.id == paragraph.id })
        #expect(updatedBlock.blockType == .paragraph,
                "an escaped '\\---' must stay a paragraph, not convert to horizontal_rule")
    }

    // MARK: - A rule row edited (t-fd0d907e)
    //
    // Markdown mode pairs an old rule line with the new rule line the user typed in its place (same block type) as an update of
    // the EXISTING rule row, so `applyUpdateToExistingBlock` meets a row that is already a horizontal rule and a fragment that
    // is still a rule. It must stay a rule (no text, no words); only a fragment that is no longer a rule turns it back into a
    // paragraph. The same two rules hold for the temp-id merge path (`applyHorizontalRuleToggleAndImageMeta`).

    private static let ruleSeed = "# Doc\n\nBefore.\n\n---\n\nAfter."

    private struct SeededRule {
        let db: ProjectDatabase
        let pid: String
        let rule: Block
    }

    private func seededRule() throws -> SeededRule {
        let db = try TestFixtureFactory.createTemporary(content: Self.ruleSeed)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let rule = try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.blockType == .horizontalRule })
        return SeededRule(db: db, pid: pid, rule: rule)
    }

    private func stored(_ id: String, in db: ProjectDatabase) throws -> Block {
        try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.id == id })
    }

    @Test("An existing rule row updated to another rule line stays a horizontal_rule with no text and no words",
          arguments: ["-----", "***", "___", "----------"])
    func ruleRowUpdatedToAnotherRuleStaysARule(_ newLine: String) throws {
        let seed = try seededRule()
        let (db, pid, rule) = (seed.db, seed.pid, seed.rule)
        #expect(rule.markdownFragment == "---")

        let update = BlockUpdate(id: rule.id, textContent: "", markdownFragment: newLine, headingLevel: nil, blockType: "horizontal_rule")
        _ = try db.applyBlockChangesFromEditor(BlockChanges(updates: [update]), for: pid)

        let after = try stored(rule.id, in: db)
        #expect(after.blockType == .horizontalRule, "'---' edited to '\(newLine)' is stored as \(after.blockType.rawValue)")
        #expect(after.markdownFragment == newLine)
        #expect(after.textContent.isEmpty, "a rule row stores no text, got \(after.textContent.debugDescription)")
        #expect(after.wordCount == 0)
    }

    @Test("An existing rule row whose fragment is no longer a rule is turned back into a paragraph")
    func ruleRowEditedIntoTextBecomesAParagraph() throws {
        let seed = try seededRule()
        let (db, pid, rule) = (seed.db, seed.pid, seed.rule)

        let update = BlockUpdate(id: rule.id, textContent: "two words", markdownFragment: "two words", headingLevel: nil, blockType: "paragraph")
        _ = try db.applyBlockChangesFromEditor(BlockChanges(updates: [update]), for: pid)

        let after = try stored(rule.id, in: db)
        #expect(after.blockType == .paragraph)
        #expect(after.textContent == "two words")
        #expect(after.wordCount == 2)
    }

    @Test("A rule inserted and updated to another rule line in one batch (the temp-id merge path) stays a horizontal_rule")
    func mergedRuleUpdatedToAnotherRuleStaysARule() throws {
        let seed = try seededRule()
        let (db, pid, anchor) = (seed.db, seed.pid, seed.rule)

        let insert = BlockInsert(tempId: "temp-hr-1", blockType: "horizontal_rule", textContent: "", markdownFragment: "---",
                                 headingLevel: nil, afterBlockId: anchor.id)
        let update = BlockUpdate(id: "temp-hr-1", textContent: "", markdownFragment: "-----", headingLevel: nil, blockType: "horizontal_rule")
        let mapping = try db.applyBlockChangesFromEditor(BlockChanges(updates: [update], inserts: [insert]), for: pid)

        let permanentId = try #require(mapping["temp-hr-1"])
        let minted = try stored(permanentId, in: db)
        #expect(minted.markdownFragment == "-----")
        #expect(minted.blockType == .horizontalRule, "the merge path stored '---' edited to '-----' as \(minted.blockType.rawValue)")
        #expect(minted.textContent.isEmpty)
        #expect(minted.wordCount == 0)
    }

    @Test("A rule inserted and updated to plain text in one batch (the temp-id merge path) becomes a paragraph")
    func mergedRuleUpdatedToTextBecomesAParagraph() throws {
        let seed = try seededRule()
        let (db, pid, anchor) = (seed.db, seed.pid, seed.rule)

        let insert = BlockInsert(tempId: "temp-hr-2", blockType: "horizontal_rule", textContent: "", markdownFragment: "---",
                                 headingLevel: nil, afterBlockId: anchor.id)
        let update = BlockUpdate(id: "temp-hr-2", textContent: "two words", markdownFragment: "two words", headingLevel: nil, blockType: "paragraph")
        let mapping = try db.applyBlockChangesFromEditor(BlockChanges(updates: [update], inserts: [insert]), for: pid)

        let permanentId = try #require(mapping["temp-hr-2"])
        let minted = try stored(permanentId, in: db)
        #expect(minted.blockType == .paragraph)
        #expect(minted.textContent == "two words")
        #expect(minted.wordCount == 2)
    }
}
