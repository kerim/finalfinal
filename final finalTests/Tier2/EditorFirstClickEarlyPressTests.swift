//
//  EditorFirstClickEarlyPressTests.swift
//  final finalTests
//
//  Tier 2 (t-fa730ae3): a Cmd-Z pressed after the editor-first Delete Section click has changed the editor but BEFORE Swift has applied
//  the click's batch, recorded the entry and pushed the descriptor. Rich Text used to route that press to a plain text undo, because the
//  page's descriptor was still empty; the page now sets `{ undoTopOpId: opId }` itself when the click succeeds (the web tests are
//  web/milkdown/src/__tests__/undo-top-at-click.test.ts), so the press names the click, and it reaches Swift while the click's turn still
//  holds the structural gate.
//
//  THE SEQUENCE. The scripted editor answers the click as always. In the same stretch, as the real page does, it takes the click's id as its
//  own undo top and the user presses Cmd-Z: the request arrives at `handleStructuralRequest` while the click's turn is still running (no
//  entry is on the undo stack yet and no descriptor has been pushed). The test then checks that
//    - the press was HELD on the gate, not refused, not answered `fallback`, not run against an empty stack;
//    - the click's turn recorded the entry and pushed `{ undoTopOpId: <the click's id> }` BEFORE the press reached the editor;
//    - the press then ran as the quick undo of that very click and the section is back in the database.
//
//  WHAT THIS DOES NOT COVER. The page is a stand-in: the rig sets "the page's undo top" by itself when it answers the click, so this suite
//  proves nothing about the real page's set (that is the web tests' job) or about how a real Cmd-Z keydown is routed. It covers Swift's half
//  only: a press that names the click before Swift's push waits its turn and is then carried out as the click's quick undo. The click here
//  is a Delete Section; the Duplicate, the drag and the three restores take the same gate and the same `resolveOutcome`, but their quick
//  undo is not run by this suite. Real keystroke timing, and the real WKWebView message order, are not exercised.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import GRDB
import Testing
@testable import final_final

/// What the stand-in page does at the click: it takes the click's id as its undo top and sends the Cmd-Z that names it.
@MainActor
private final class ClickPage {
    /// The page's own undo top (`{ undoTopOpId }`), set when it answered the click.
    var undoTop: String?
    /// The press, started in the click's own stretch.
    var press: QuickUndoChildRun?
    /// What Swift held at the moment the press was sent: entries on the undo stack, and descriptor pushes made so far.
    var undoStackCountAtPress: Int?
    var descriptorPushesAtPress: Int?

    func clickAnswered(opId: String, rig: EditorFirstRig) {
        undoTop = opId
        undoStackCountAtPress = rig.unifiedUndo.undoStack.count
        descriptorPushesAtPress = rig.scripts(containing: "setUndoDescriptor").count
        let run = QuickUndoChildRun()
        press = run
        Task { @MainActor in
            await rig.controller.handleStructuralRequest(opId: opId, direction: .undo)
            run.done = true
        }
    }
}

@Suite("Delete Section: a Cmd-Z pressed before Swift's descriptor push (t-fa730ae3, Tier 2)", .serialized, .timeLimit(.minutes(4)))
@MainActor
struct EditorFirstClickEarlyPressTests: QuickUndoFixtures {

    @Test("A Cmd-Z naming the click, sent before Swift has recorded it, is held on the gate and then runs as that click's quick undo")
    func testPressMadeBeforeSwiftsPushIsHeldThenRunsAsTheQuickUndo() async throws {
        let rig = try makeArticleRig()
        let root = try rig.heading(Self.villageRegisters)
        let subtree = try #require(try rig.db.sectionBlockIds(rootId: root.id, projectId: rig.pid))
        try rig.setReply(.init(removedLeaderIds: [root.id]), forRoot: root.id)

        let pushesBefore = rig.scripts(containing: "setUndoDescriptor").count
        let page = ClickPage()
        rig.sync.testJSEvaluator = { [weak rig, page] script in
            guard let rig else { return nil }
            let answer = try await rig.answerScript(script)
            let call = EditorFirstRig.innerRouteScript(script)
            if call.contains("deleteSectionEditorFirst"), let opId = EditorFirstRig.stringLiterals(in: call).first {
                page.clickAnswered(opId: opId, rig: rig)
            }
            return answer
        }

        let outcome = await rig.controller.performSectionDelete(rootId: root.id)

        #expect(outcome == .performed)
        let opId = try #require(page.undoTop, "the stand-in page never saw the click")
        #expect(page.undoStackCountAtPress == 0, "premise: Swift had already recorded the click when the press arrived")
        #expect(page.descriptorPushesAtPress == pushesBefore, "premise: Swift had already pushed a descriptor when the press arrived")

        let press = try #require(page.press)
        let pressEnded = await rig.awaitRuns([press])
        #expect(pressEnded, "the held press never ran")
        let settled = await rig.waitUntilSettled()
        #expect(settled, "the quick undo's follow-up work did not settle")

        // The press was carried out, as the quick undo of the click: not refused, not handed back to the editor as a text undo.
        #expect(rig.replyWords() == ["undo performed"], "got \(rig.replyWords())")
        #expect(rig.quickUndoScripts.count == 1, "the quick undo was not asked exactly once: \(rig.quickUndoScripts.count)")
        #expect(rig.unifiedUndo.undoStack.isEmpty, "the click is still on the undo stack")
        #expect(rig.unifiedUndo.redoStack.map(\.id.uuidString) == [opId], "the undone entry is not the click")

        // It waited for the click's turn: the entry was recorded and the descriptor pushed (naming the click) before the editor was asked.
        let events = rig.events.items
        let pushIndex = try #require(
            events.firstIndex(where: { $0.contains("setUndoDescriptor") && $0.contains(opId) }),
            "the click's turn pushed no descriptor naming the click")
        let undoIndex = try #require(
            events.firstIndex(where: { $0.contains("undoSectionDeleteEditorFirst") }), "the editor was never asked to undo")
        #expect(pushIndex < undoIndex, "the press reached the editor before the click's turn pushed its descriptor")

        #expect(try rig.missingRowCount(subtree) == 0, "the section is not back in the database")
    }
}
