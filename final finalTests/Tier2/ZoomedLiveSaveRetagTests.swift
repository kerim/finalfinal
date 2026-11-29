//
//  ZoomedLiveSaveRetagTests.swift
//  final finalTests
//
//  Feedback round 4b (break-zoom-notes, t-d75f855f; fb4-diag-V6RT.md, fb4b-verdict.md): typing lost when a zoomed Rich Text live save
//  (the idle backup, Save Version, export) runs mid-typing. The save reads the zoomed page, rewrites the zoom range's rows (new ids and
//  a new write epoch), then pushes the range's ids. A key typed after the read was reported under the old epoch, refused and still
//  acknowledged, and the zoomed push reset the page's baseline over it. The fix: that ranged push carries `wholeDocumentWrite` and the
//  read token, so the page re-tags and re-reports the typing (web test zoomed-live-save-retag.test.ts); and typing in a zoom now counts
//  as activity for the idle backup. Here, on a real `BlockSyncService`, writer and database with a scripted page (`TransitionRig`):
//    S1  the zoomed live save's push carries `wholeDocumentWrite` and the read token, and no managed set (must fail today);
//    S2  the zoom-in catch-up and the hop's catch-up pushes carry neither (M1: they follow no recorded read);
//    S3  a re-tag's insert and delete written while zoomed land inside the zoom range (M3);
//    S4  typing while zoomed restarts the auto-backup idle timer (must fail today).
//  Round 4c (fb4c-diag-E1.md; fb4b-verdict.md, second follow-up ruling):
//    S6  a Rich Text live save, zoomed and unzoomed, leaves Swift's copy at the page's last report: it does not adopt its read, so the
//        editor view has nothing to push and the page is never replaced by the older read (fix A; must fail today);
//    S7  the zoomed footnote insertion's Rich Text end replaces only the page's mini-Notes tail and assigns nothing from its read to
//        Swift's copy, then takes the page's own text (fix B; must fail today).
//

import Foundation
import SwiftUI
import Testing
@testable import final_final

/// What the pushes handed the page, recorded from inside the push's closures.
private final class PushRecord: @unchecked Sendable {
    var options: [[String: Any]] = []
    var ids: [[String]] = []
}

/// S7: the tail calls the page got, and Swift's copy at the push and at the tail call.
private final class TailRecord: @unchecked Sendable {
    var tailCalls: [String] = []
    var copyAtTail: [String] = []
    var copyAtPush: [String] = []
}

@Suite("Feedback round 4b: the zoomed live save's push lets the page re-send the typing made since its read (t-d75f855f)", .serialized,
       .timeLimit(.minutes(1)))
@MainActor
struct ZoomedLiveSaveRetagTests {
    private static let book = SectionCardZoomDataSafetyTests.book

    /// A Rich Text rig with the Outline's sections as the app builds them, every push recorded.
    private func rig() throws -> (TransitionRig, PushRecord) {
        let rig = try TransitionRig(markdown: Self.book)
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        rig.editorState.editorMode = .wysiwyg
        let record = PushRecord()
        rig.sync.testPushBlockIdsOptionsHook = { options in record.options.append(options) }
        rig.sync.testPushBlockIdsHook = { ids in record.ids.append(ids) }
        return (rig, record)
    }

    private func firstBreakCard(_ rig: TransitionRig) throws -> SectionViewModel {
        try #require(rig.editorState.sections.filter(\.isPseudoSection).min { $0.sortOrder < $1.sortOrder }, "set-up: § cards")
    }

    /// The Rich Text zoom state a zoom into `cardId` leaves, with `content` the zoomed page's text.
    @discardableResult
    private func zoom(_ rig: TransitionRig, into cardId: String, mode: ZoomMode) throws -> ZoomInTarget {
        let target = try #require(
            try rig.editorState.buildZoomInTarget(sectionId: cardId, mode: mode, db: rig.db, pid: rig.pid), "set-up: the zoom finds its section")
        rig.editorState.zoomedSectionId = cardId
        rig.editorState.zoomedSectionIds = target.descendantIds
        rig.editorState.zoomedBlockRange = target.range
        rig.editorState.content = target.document.markdown
        return target
    }

    /// The page answers the whole-write read with `text`, marked zoomed (unless `zoomed` is false) and Rich Text, under `token`; with
    /// `reports` (round 4d), it also names its report session and the last report number posted in the read's own page turn.
    private func pageAnswers(
        _ rig: TransitionRig, _ text: String, token: Int, zoomed: Bool = true, reports: (session: String, through: Int)? = nil
    ) {
        rig.sync.testJSEvaluator = { (script: String) async throws -> Any? in
            if script.contains("getContentForWholeWrite") {
                var reply: [String: Any] = ["markdown": text, "token": token, "zoomed": zoomed, "mode": "richtext"]
                if let reports {
                    reply["reportSession"] = reports.session
                    reply["reportThrough"] = reports.through
                    reply["reportsHeld"] = false
                }
                return reply
            }
            if script.contains("beginTransition") { return #"{"ok":true,"token":7,"batch":{"updates":[],"inserts":[],"deletes":[]}}"# }
            if script.contains("swapTransition") {
                return #"{"ok":false,"reason":"refusedForTest","batch":{"updates":[],"inserts":[],"deletes":[]}}"#
            }
            if script.contains("endTransition") { return #"{"ended":true}"# }
            if script.contains("confirmBlockIds") { return true }
            return script.contains("getContent") ? text : nil
        }
    }

    @Test("S1: the zoomed live save's ranged push carries wholeDocumentWrite and the read token, and no managed set")
    func zoomedLiveSavePushCarriesTheReadToken() async throws {
        let (rig, record) = try rig()
        let target = try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow)
        let typed = target.document.markdown.replacingOccurrences(of: "P4 is the middle of the second part.", with: "P4 is the middle.")
        pageAnswers(rig, typed, token: 42)

        let wrote = await rig.editorState.flushLiveContentToDatabase(caller: .idleBackup) { await rig.sync.fetchContentForWholeWrite() }

        #expect(wrote, "set-up: the zoomed live save wrote nothing")
        let options = try #require(record.options.last, "the zoomed live save pushed no ids")
        #expect(options["wholeDocumentWrite"] as? Bool == true, "the zoomed live save's push does not ask the page to re-tag: \(options)")
        #expect((options["readToken"] as? Int) == 42, "the zoomed live save's push does not name the read its rows were written from")
        #expect(options["managedBlockIds"] == nil, "a ranged push sent the managed set")
        let ids = try #require(record.ids.last)
        let rowCount = try rig.blocks().count
        #expect(!ids.isEmpty && ids.count < rowCount, "the push was not ranged (\(ids.count) ids of \(rowCount) rows)")
    }

    @Test("S5: a zoomed footnote insertion writes the range from its recorded read and pushes with wholeDocumentWrite and the read token")
    func zoomedFootnoteInsertionWritesFromTheReadAndCarriesTheToken() async throws {
        let (rig, record) = try rig()
        let target = try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow)
        // The page after Cmd-Shift-N and more typing: what the post-commit read returns.
        let typed = target.document.markdown.replacingOccurrences(
            of: "P4 is the middle of the second part.", with: "P4 is the middle of the second part. Typed after the insert.")
        pageAnswers(rig, typed, token: 77)

        let read = await rig.editorState.zoomedFootnoteRead(rig.sync)
        await rig.editorState.saveZoomedFootnoteBodyAndPushIds(rig.sync, read: read, projectId: rig.pid)

        #expect(read.recorded, "the post-commit read is not a recorded read")
        #expect(try rig.blocks().contains { $0.markdownFragment == "P4 is the middle of the second part. Typed after the insert." },
                "the body range was not written from the read: the typing in it is not in the rows")
        let options = try #require(record.options.last, "the insertion pushed no ids")
        #expect(options["wholeDocumentWrite"] as? Bool == true, "the insertion's push does not ask the page to re-tag: \(options)")
        #expect((options["readToken"] as? Int) == 77, "the insertion's push does not name the read the range was written from")
    }

    @Test("S6: a Rich Text live save, zoomed and unzoomed, does not adopt its read: Swift's copy stays the page's last report")
    func richTextLiveSaveLeavesSwiftsCopyAtThePagesReport() async throws {
        for zoomed in [true, false] {
            let (rig, record) = try rig()
            if zoomed { try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow) }
            // What the page last reported (Swift's copy; the editor view's `lastPushedContent` holds the same), and the read the save
            // makes a moment later, with typing in it the page has not reported yet.
            let lastReport = rig.editorState.content
            let read = lastReport.replacingOccurrences(
                of: "P4 is the middle of the second part.", with: "P4 is the middle of the second part. Typed before the read.")
            try #require(read != lastReport, "set-up: the read differs from the page's last report")
            pageAnswers(rig, read, token: 31, zoomed: zoomed)

            let wrote = await rig.editorState.flushLiveContentToDatabase(caller: .saveVersion) { await rig.sync.fetchContentForWholeWrite() }

            let place = zoomed ? "zoomed" : "unzoomed"
            #expect(wrote, "set-up (\(place)): the live save wrote nothing")
            #expect(try rig.blocks().contains { $0.markdownFragment == "P4 is the middle of the second part. Typed before the read." },
                    "set-up (\(place)): the rows were not written from the read")
            #expect(!record.options.isEmpty, "set-up (\(place)): the live save pushed no ids")
            // MilkdownEditor.updateNSView replaces the whole page whenever `content` differs from what the page last reported
            // (`shouldPushContent`): a copy moved to the older read is exactly that replace.
            #expect(rig.editorState.content == lastReport,
                    "the \(place) live save put its read in Swift's copy, so the editor view would replace the page with it")
        }
    }

    @Test("S7: the zoomed footnote insertion replaces only the page's mini-Notes tail and assigns nothing from its read to Swift's copy")
    func zoomedFootnoteInsertionReplacesOnlyTheTail() async throws {
        let (rig, record) = try rig()
        let target = try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow)
        let lastReport = rig.editorState.content
        let read = target.document.markdown.replacingOccurrences(
            of: "P4 is the middle of the second part.", with: "P4 is the middle of the second part.[^2] Typed after the insert.")
        let miniNotes = "\n\n<!-- ::zoom-notes:: -->\n# Notes\n\n[^2]: The new note.\n"
        // The page as it is once the tail is in: the read's body (and whatever was typed since), then the new mini-Notes.
        let livePage = SectionSyncService.stripZoomNotes(from: read).stripped + " And more." + miniNotes
        let seen = TailRecord()
        let editorState = rig.editorState
        rig.sync.testPushBlockIdsHook = { ids in
            record.ids.append(ids)
            seen.copyAtPush.append(editorState.content)
        }
        rig.sync.testJSEvaluator = { (script: String) async throws -> Any? in
            if script.contains("getContentForWholeWrite") {
                let reply: [String: Any] = ["markdown": read, "token": 55, "zoomed": true, "mode": "richtext"]
                return reply
            }
            if script.contains("replaceZoomNotesTail") {
                seen.tailCalls.append(script)
                seen.copyAtTail.append(editorState.content)
                return true
            }
            if script.contains("confirmBlockIds") { return true }
            return script.contains("getContent") ? livePage : nil
        }
        let tailCalls = { seen.tailCalls }
        let copyAtTail = { seen.copyAtTail }
        let copyAtPush = { seen.copyAtPush }
        let freshRead = await rig.editorState.zoomedFootnoteRead(rig.sync)
        rig.editorState.contentState = .bibliographyUpdate

        let ranged = await rig.editorState.finishZoomedFootnoteInsertionRichText(
            rig.sync, read: freshRead, miniNotes: miniNotes, projectId: rig.pid)

        #expect(ranged, "set-up: the zoom had no range")
        #expect(tailCalls().count == 1,
                "the insertion did not replace the page's mini-Notes tail through the tail call (\(tailCalls().count) calls)")
        #expect(tailCalls().first?.contains("[^2]: The new note.") == true, "the tail call does not carry the new mini-Notes")
        #expect(!copyAtPush().isEmpty && copyAtPush().allSatisfy { $0 == lastReport },
                "Swift's copy held text built from the read when the ids were pushed")
        #expect(copyAtTail().allSatisfy { $0 == lastReport }, "Swift's copy held text built from the read when the tail went in")
        #expect(rig.editorState.content == livePage, "Swift's copy did not take the page's own text at the end")
        #expect(rig.editorState.contentState == .idle, "the insertion left the content state busy")
        #expect(try rig.blocks().contains { $0.markdownFragment == "P4 is the middle of the second part.[^2] Typed after the insert." },
                "the body range was not written from the read")
    }

    @Test("S9: a Return's report the live save's read holds, delivered after the write, is not applied again: one copy in the rows")
    func reportTheReadHoldsIsNotAppliedAfterTheWrite() async throws {
        for zoomed in [true, false] {
            let (rig, _) = try rig()
            if zoomed { try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow) }
            let place = zoomed ? "zoomed" : "unzoomed"
            let para4 = try rig.block(startingWith: "P4 is the middle")
            // The page after a Return at the end of P4 and a few words: the read holds the new paragraph, and the page posted its
            // report (number 1 of session "s9") in the read's own page turn.
            let read = rig.editorState.content.replacingOccurrences(
                of: "P4 is the middle of the second part.", with: "P4 is the middle of the second part.\n\nA new paragraph.")
            pageAnswers(rig, read, token: 91, zoomed: zoomed, reports: (session: "s9", through: 1))

            let wrote = await rig.editorState.flushLiveContentToDatabase(caller: .saveVersion) { await rig.sync.fetchContentForWholeWrite() }
            try #require(wrote, "set-up (\(place)): the live save wrote nothing")
            try #require(try rig.blocks().filter { $0.markdownFragment == "A new paragraph." }.count == 1,
                         "set-up (\(place)): the write did not make the new paragraph's row from the read")

            // That report reaches Swift only now, after the write (WebKit may deliver it after the read's answer): an insert under its
            // temp id, anchored on P4's id from before the write.
            let insert = BlockInsert(
                tempId: "temp-return", blockType: "paragraph", textContent: "A new paragraph.", markdownFragment: "A new paragraph.",
                headingLevel: nil, afterBlockId: para4.id)
            rig.sync.reportApplier.receive(
                IncomingReport(number: 1, session: "s9", changes: BlockChanges(inserts: [insert]), detectedAt: 0), via: .message)
            let clock = ContinuousClock()
            let end = clock.now.advanced(by: .seconds(5))
            while rig.sync.reportApplier.decidedThrough(session: "s9") < 1, clock.now < end {
                try await Task.sleep(for: .milliseconds(10))
            }

            #expect(rig.sync.reportApplier.decidedThrough(session: "s9") >= 1, "set-up (\(place)): the late report was never decided")
            let copies = try rig.blocks().filter { $0.markdownFragment == "A new paragraph." }.count
            #expect(copies == 1, "the \(place) live save's late report was applied again: \(copies) copies of the new paragraph in the rows")
        }
    }

    @Test("S2: the zoom-in catch-up and the hop's catch-up push the range's ids without wholeDocumentWrite or a read token (M1)")
    func catchUpPushesCarryNoReadToken() async throws {
        let (rig, record) = try rig()
        let chapter = try #require(rig.editorState.sections.first { $0.title == "Impact on Language" }, "set-up: the chapter card")
        let breakCard = try firstBreakCard(rig)
        pageAnswers(rig, "unused", token: 9)

        // The zoom in from the whole book, its swap refused: the catch-up pushes ids.
        _ = await rig.editorState.zoomToSectionCarried(chapter.id, mode: .full)
        try #require(rig.editorState.zoomedSectionId == chapter.id, "set-up: the catch-up zoomed in")
        // The hop from the chapter to its § card, its swap refused: the hop's catch-up pushes ids.
        _ = await rig.editorState.zoomToSectionCarried(breakCard.id, mode: .full)
        try #require(rig.editorState.zoomedSectionId == breakCard.id, "set-up: the hop's catch-up zoomed in")

        try #require(record.options.count >= 2, "set-up: the two catch-ups pushed ids \(record.options.count) times")
        for options in record.options {
            #expect(options["wholeDocumentWrite"] == nil, "a catch-up push asked the page to re-tag with no recorded read: \(options)")
            #expect(options["readToken"] == nil, "a catch-up push sent a read token: \(options)")
        }
    }

    @Test("S3: a re-tag's insert and delete written while zoomed land inside the zoom range, not at the end of the book (M3)")
    func retagInsertAndDeleteLandInTheRange() async throws {
        let (rig, _) = try rig()
        let target = try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow)
        let para3 = try rig.block(startingWith: "P3 follows")
        let para4 = try rig.block(startingWith: "P4 is the middle")
        let para5 = try rig.block(startingWith: "P5 ends")
        let isOutside = { (block: Block) in
            block.sortOrder < target.range.start || (target.range.end.map { block.sortOrder >= $0 } ?? false)
        }
        let outsideBefore = try rig.blocks().filter(isOutside).map { "\($0.id)|\($0.markdownFragment)" }
        // What the page's re-tag sends: a block re-tagged as new (a temp id, anchored on its range neighbours) and an id the read had
        // that the page no longer holds.
        let insert = #"{"tempId":"temp-retag","blockType":"paragraph","textContent":"Re-sent after the read.","#
            + #""markdownFragment":"Re-sent after the read.","headingLevel":null,"afterBlockId":""# + para3.id
            + #"","beforeBlockId":""# + para5.id + #""}"#
        let batch = try JSONDecoder().decode(
            BlockChanges.self,
            from: Data((#"{"updates":[],"inserts":["# + insert + #"],"deletes":[""# + para4.id + #""]}"#).utf8))

        let seq = try #require(rig.sync.writeTransitionBatch(batch), "set-up: the batch had no writer turn")
        #expect(await rig.sync.awaitTransitionBarrier(through: seq, timeout: 5))

        let rows = try rig.blocks()
        let inserted = try #require(rows.first { $0.markdownFragment == "Re-sent after the read." }, "the re-sent block was not written")
        let range = try #require(rig.editorState.zoomedBlockRange)
        #expect(inserted.sortOrder >= range.start && (range.end.map { inserted.sortOrder < $0 } ?? true),
                "the re-sent block landed outside the zoom range (sortOrder \(inserted.sortOrder), range \(range))")
        let after3 = try #require(rows.first { $0.id == para3.id })
        let after5 = try #require(rows.first { $0.id == para5.id })
        #expect(inserted.sortOrder > after3.sortOrder && inserted.sortOrder < after5.sortOrder, "the re-sent block is not between its neighbours")
        #expect(!rows.contains { $0.id == para4.id }, "the id removed since the read was not deleted")
        let outsideAfter = rows.filter { $0.id != inserted.id && $0.id != para4.id }
            .filter { row in !(row.sortOrder >= range.start && (range.end.map { row.sortOrder < $0 } ?? true)) }
            .map { "\($0.id)|\($0.markdownFragment)" }
        #expect(Set(outsideAfter) == Set(outsideBefore), "a row outside the range was touched")
    }

    @Test("S4: typing while zoomed counts as activity: it restarts the auto-backup idle timer")
    func zoomedTypingRestartsTheIdleTimer() throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.book)
        let projectId = try TestFixtureFactory.getProjectId(from: db)
        let editorState = EditorViewState()
        editorState.projectDatabase = db
        editorState.currentProjectId = projectId
        editorState.zoomedSectionId = "a-zoomed-section"
        let autoBackup = AutoBackupService()
        autoBackup.configure(database: db, projectId: projectId)
        defer { autoBackup.reset() }
        let services = ContentSyncServices(
            sectionSync: SectionSyncService(), annotationSync: AnnotationSyncService(), bibliographySync: BibliographySyncService(),
            footnoteSync: FootnoteSyncService(), autoBackup: autoBackup, documentManager: DocumentManager.shared, scanMemo: MarkdownScanMemo())
        #expect(!autoBackup.hasUnsavedChanges, "premise: no activity yet")

        ContentSyncObserverHost<EmptyView>.handleContentChange("P4 typed while zoomed.", editorState: editorState, services: services)

        #expect(autoBackup.hasUnsavedChanges, "typing while zoomed did not count as activity: the idle backup keeps its old 60 s timer")
    }
}
