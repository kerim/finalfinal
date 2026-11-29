//
//  MarkdownIdleBackupReadTests.swift
//  final finalTests
//
//  Feedback round 3 (break-zoom-notes): the user's book was doubled. In their session (16:00:52-16:00:53 IST), zoomed into a § section
//  in Markdown, the app's idle backup ran its live save (`EditorViewState.flushLiveContentToDatabase`, AutoBackupService.swift) just as
//  they switched to Rich Text. Its read came back with the WHOLE book (the log's "[FLUSH] Input length=721346, parsed 1089 blocks
//  (zoomed)"), and the zoomed branch of `flushContentToDatabase` wrote that whole book over the rows of the § section: a second copy of
//  the book after "1.2 The Village Registers", its Notes and Bibliography included. The automatic version saved a second later
//  (16:00:54) already holds the doubled text.
//
//  The judge's ruling (A1-A4, EditorViewState+LiveSave.swift): a zoom range takes only a read the page marks as zoomed and Rich Text; in
//  Markdown the save takes the Markdown text, never the Rich Text page's; Save Version and export are held until a switch or zoom ends;
//  the idle backup skips the tick. A read is handed to the live save here exactly as `fetchContentForWholeWrite` leaves it: the text,
//  and the page's marks in `BlockSyncService.lastWholeWriteReadMarks`.
//
//  Item B (the false "could not be found" notice, 16:00:49): `resolveOutlineCardId`.
//
//  Synthetic text only (the user's book is never used in a test).
//

import Foundation
import Testing
@testable import final_final

@Suite("A live save never writes a read that does not fit the editor; a stale Outline card is found again (feedback round 3)",
       .serialized, .timeLimit(.minutes(1)))
@MainActor
struct MarkdownIdleBackupReadTests {
    private static let book = SectionCardZoomDataSafetyTests.book
    private static let notFound = "Couldn't zoom into this section because it could not be found."

    private func rig(markdown: Bool = true) throws -> TransitionRig {
        let rig = try TransitionRig(markdown: Self.book)
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        rig.editorState.editorMode = markdown ? .source : .wysiwyg
        return rig
    }

    /// The non-empty rows in the app's order, as text.
    private func rowTexts(_ rig: TransitionRig) throws -> [String] {
        try rig.blocks().map(\.markdownFragment).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func firstBreakCard(_ rig: TransitionRig) throws -> SectionViewModel {
        try #require(rig.editorState.sections.filter(\.isPseudoSection).min { $0.sortOrder < $1.sortOrder }, "set-up: § cards")
    }

    /// The zoom state a zoom into `cardId` leaves (the carried zoom's; this rig has no scripted Markdown page), with `content` the zoomed
    /// text as Swift holds it.
    @discardableResult
    private func zoom(_ rig: TransitionRig, into cardId: String, mode: ZoomMode) throws -> ZoomInTarget {
        let target = try #require(
            try rig.editorState.buildZoomInTarget(sectionId: cardId, mode: mode, db: rig.db, pid: rig.pid), "set-up: the zoom finds its section")
        rig.editorState.zoomedSectionId = cardId
        rig.editorState.zoomedSectionIds = target.descendantIds
        rig.editorState.zoomedBlockRange = target.range
        rig.editorState.content = MarkdownLeaderMap.recordText(fromRaw: rig.editorState.markdownZoomInText(target))
        return target
    }

    /// The Rich Text page's whole-write read as `fetchContentForWholeWrite` leaves it: `text`, marked by the page.
    private func pageRead(_ rig: TransitionRig, _ text: String, zoomed: Bool) -> String {
        rig.sync.lastWholeWriteReadMarks = WholeWriteReadMarks(zoomed: zoomed, richText: true)
        return text
    }

    /// The page answers `getContentForWholeWrite` with `text` and these marks (what `fetchContentForWholeWrite` reads in production).
    private func pageAnswers(_ rig: TransitionRig, _ text: String, zoomed: Bool) {
        rig.sync.testJSEvaluator = { (script: String) async throws -> Any? in
            if script.contains("getContentForWholeWrite") {
                let reply: [String: Any] = ["markdown": text, "token": 1, "zoomed": zoomed, "mode": "richtext"]
                return reply
            }
            return script.contains("getContent") ? text : nil
        }
    }

    private func expectNotDoubled(_ rig: TransitionRig, before: [String]) throws {
        let after = try rowTexts(rig)
        #expect(after.filter { $0 == "# Notes" }.count == 1, "the Notes heading is in the rows \(after.filter { $0 == "# Notes" }.count) times")
        #expect(after == before, "the live save wrote a whole-book read over the zoom range: \(before.count) rows became \(after.count)")
    }

    // MARK: A: the read must fit the editor

    @Test("Markdown, zoomed into the first § card: the idle backup's live save does not write the whole book into the § section")
    func sectionZoomIsNotDoubled() async throws {
        let rig = try rig()
        try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow)
        let before = try rowTexts(rig)

        await rig.editorState.flushLiveContentToDatabase(caller: .idleBackup) { pageRead(rig, Self.book, zoomed: false) }

        try expectNotDoubled(rig, before: before)
    }

    @Test("Markdown, zoomed into a heading: the idle backup's live save does not write the whole book into the chapter (heading zoom)")
    func headingZoomIsNotDoubled() async throws {
        let rig = try rig()
        let card = try #require(rig.editorState.sections.first { $0.title == "Impact on Language" }, "set-up: the chapter card")
        try zoom(rig, into: card.id, mode: .full)
        let before = try rowTexts(rig)

        await rig.editorState.flushLiveContentToDatabase(caller: .idleBackup) { pageRead(rig, Self.book, zoomed: false) }

        try expectNotDoubled(rig, before: before)
    }

    @Test("Rich Text, zoomed into the first § card: a whole-book read the page did not mark as zoomed is not written over the § section")
    func richTextZoomedReadNotMarkedZoomedIsRefused() async throws {
        let rig = try rig(markdown: false)
        try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow)
        let before = try rowTexts(rig)

        let wrote = await rig.editorState.flushLiveContentToDatabase(caller: .saveVersion) { pageRead(rig, Self.book, zoomed: false) }
        #expect(!wrote, "the live save reported a write of a read not marked zoomed")
        try expectNotDoubled(rig, before: before)

        // Not marked at all (a page without the marks): refused too.
        let wroteUnmarked = await rig.editorState.flushLiveContentToDatabase(caller: .export) { Self.book }
        #expect(!wroteUnmarked, "the live save reported a write of an unmarked read")
        try expectNotDoubled(rig, before: before)
    }

    @Test("Markdown, not zoomed: the idle backup's live save does not put back the old Rich Text page's text over Markdown typing")
    func unzoomedMarkdownTypingIsKept() async throws {
        let rig = try rig()
        let typed = Self.book.replacingOccurrences(of: "P4 is the middle of the second part.", with: "P4 was retyped in Markdown.")
        rig.editorState.content = typed   // the Markdown typing, reached Swift (the page's push), not yet in the rows

        await rig.editorState.flushLiveContentToDatabase(caller: .idleBackup) { pageRead(rig, Self.book, zoomed: false) }

        #expect(try rowTexts(rig).contains("P4 was retyped in Markdown."),
                """
                the live save put the old Rich Text page's text back: \
                the Markdown typing is gone from the rows
                """)
    }

    @Test("Save Version in Markdown, not zoomed, after Markdown typing: the saved rows hold the typing, not the Rich Text page's text")
    func saveVersionInMarkdownKeepsTheTyping() async throws {
        let rig = try rig()
        pageAnswers(rig, Self.book, zoomed: false)   // the Rich Text page left over from before the switch: the book before the typing
        let typed = Self.book.replacingOccurrences(of: "P4 is the middle of the second part.", with: "P4 was retyped in Markdown.")
        rig.editorState.content = typed

        await rig.editorState.liveSaveForCommand(caller: .saveVersion)

        #expect(try rowTexts(rig).contains("P4 was retyped in Markdown."), "the Markdown typing is missing from the saved version")
    }

    @Test("export in Markdown, zoomed into the first § card, after Markdown typing: the rows hold the typing once, the book is not doubled")
    func exportInMarkdownZoomedKeepsTheTyping() async throws {
        let rig = try rig()
        pageAnswers(rig, Self.book, zoomed: false)
        try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow)
        rig.editorState.content = rig.editorState.content.replacingOccurrences(
            of: "P4 is the middle of the second part.", with: "P4 was retyped while zoomed.")

        await rig.editorState.liveSaveForCommand(caller: .export)

        let rows = try rowTexts(rig)
        #expect(rows.filter { $0 == "P4 was retyped while zoomed." }.count == 1, "the Markdown typing is missing from the exported text")
        #expect(rows.filter { $0 == "# Notes" }.count == 1, "the export's live save doubled the book")
    }

    @Test("the idle backup fires while the Markdown-to-Rich Text switch is still running: it skips the tick and writes nothing")
    func idleBackupDuringTheSwitchSkipsTheTick() async throws {
        let rig = try rig(markdown: false)   // the switch has flipped the mode; its content push has not ended the transition yet
        let target = try zoom(rig, into: try firstBreakCard(rig).id, mode: .shallow)
        let zoomedText = MarkdownLeaderMap.recordText(fromRaw: rig.editorState.markdownZoomInText(target))
        pageAnswers(rig, zoomedText, zoomed: true)   // the new Rich Text page, a read that fits the zoom
        rig.editorState.contentState = .editorTransition
        let backup = AutoBackupService()
        backup.editorState = rig.editorState
        backup.configure(database: rig.db, projectId: rig.pid)
        let writesBefore = rig.editorState.outOfQueueWriteGeneration
        let versionsBefore = try rig.db.read { try Snapshot.fetchCount($0) }

        await backup.createAutoBackup(reason: "idle timeout", needsLiveFlush: true)

        #expect(rig.editorState.outOfQueueWriteGeneration == writesBefore, "the idle backup wrote the rows while the switch was still running")
        #expect(try rig.db.read { try Snapshot.fetchCount($0) } == versionsBefore, "the idle backup saved a version in the tick it should skip")
    }

    // MARK: B: a stale Outline card

    /// Zoomed into "Impact on Language" in Markdown, the zoom out saves the chapter's text over its rows (`writeZoomedNow`), which gives
    /// the § rows inside it new ids. Returns the § card as the Outline still shows it (`sections` not read again).
    private func staleBreakCardAfterChapterZoomOut(_ rig: TransitionRig) async throws -> SectionViewModel {
        let staleBreak = try firstBreakCard(rig)
        let chapter = try #require(rig.editorState.sections.first { $0.title == "Impact on Language" }, "set-up: the chapter card")
        let target = try zoom(rig, into: chapter.id, mode: .full)
        let unchanged = MarkdownLeaderMap.recordText(fromRaw: rig.editorState.markdownZoomInText(target))
        let outcome = await rig.editorState.markdownWriter.writeZoomedNow(
            overrideContent: unchanged, editorState: rig.editorState, guardsHold: { true }, refire: {})
        #expect(outcome == .proceeded, "set-up: the zoom out's save of the chapter ran")
        // Today that save gives the § row a new id (observed 2026-11-27: the old id was gone from the rows).
        rig.editorState.zoomedSectionId = nil   // the zoom out has ended; the Outline (`sections`) has not been read again yet
        rig.editorState.zoomedSectionIds = nil
        rig.editorState.zoomedBlockRange = nil
        rig.editorState.editorMode = .wysiwyg
        return staleBreak
    }

    /// Item 3 of the same session (16:00:38-16:00:49): the double-click on the stale § card ended in "[Zoom] zoomToSection(C9D8394D-…)
    /// aborted: block missing" and the notice.
    @Test("a § card double-clicked straight after the zoom out of its chapter zooms into that § section, with no notice")
    func sectionCardRightAfterChapterZoomOutIsFound() async throws {
        let rig = try rig()
        let staleBreak = try await staleBreakCardAfterChapterZoomOut(rig)

        _ = await rig.editorState.zoomToSectionCarried(staleBreak.id, mode: .shallow)

        #expect(rig.editorState.toastCenter.current?.message != Self.notFound,
                "the double-click on the § card straight after the zoom out showed the notice")
        #expect(rig.editorState.zoomedSectionId != nil, "the double-click on the § card straight after the zoom out did not zoom")
    }

    /// A scripted Markdown page for the carried Markdown zoom: `beginTransition` answers the text the page holds (zoomed or whole),
    /// `swapTransition` swaps (optionally slowly) and runs `onSwap`.
    @MainActor
    private final class Page {
        var raw: String
        var swapDelay: Duration = .zero
        var onSwap: ((String) -> Void)?
        init(raw: String) { self.raw = raw }

        func answer(_ script: String) async -> String? {
            if script.contains("beginTransition") { return Self.json(["ok": true, "token": 5, "raw": raw]) }
            if script.contains("swapTransition") {
                if swapDelay > .zero { try? await Task.sleep(for: swapDelay) }
                onSwap?(script)
                return Self.json(["ok": true, "replayed": 0, "raw": raw, "outside": NSNull()])
            }
            if script.contains("endTransition") { return #"{"ended":true}"# }
            return nil
        }

        static func json(_ object: [String: Any]) -> String {
            String(data: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), encoding: .utf8) ?? "{}"
        }
    }

    /// The Q4 VM run's R4 (run-1795783783-98918) and the user's "section could not be found" in Markdown: zoomed into "Impact on
    /// Language", a double-click on a § card inside it. The zoom in first zooms out of the chapter; that zoom out saves the chapter's text,
    /// which gives the § rows inside it new ids, and the Outline is read again (the stale card leaves `sections`) before the zoom in.
    /// Then, as `ContentView.runCarriedZoomIn` does: the carried zoom, and today's fallback zoom when it answers false.
    @Test("Markdown, zoomed into a chapter: a double-click on a § card inside it zooms into that § section, with no notice")
    func sectionCardWhileZoomedIntoItsChapterIsFound() async throws {
        let rig = try rig()
        let staleBreak = try firstBreakCard(rig)
        let chapter = try #require(rig.editorState.sections.first { $0.title == "Impact on Language" }, "set-up: the chapter card")
        let target = try zoom(rig, into: chapter.id, mode: .full)
        let page = Page(raw: rig.editorState.markdownZoomInText(target))
        var swaps = 0
        page.onSwap = { _ in
            swaps += 1
            guard swaps == 1 else { return }
            // The zoom out has swapped the whole book in: the page now holds it, and the Outline is read again.
            page.raw = Self.book
            rig.editorState.sections = []
            rig.editorState.applySectionsUpdate(from: (try? rig.db.fetchOutlineBlocks(projectId: rig.pid)) ?? [], counts: [:])
        }
        rig.editorState.transitionHolds.testMarkdownPage = { script in await page.answer(script) }

        var handled = await rig.editorState.zoomToSectionCarried(staleBreak.id, mode: .shallow)
        if !handled {   // today's fallback, as ContentView.runCarriedZoomIn takes it
            rig.editorState.contentState = .zoomTransition
            await rig.editorState.zoomToSection(staleBreak.id, mode: .shallow)
            rig.editorState.contentState = .idle
            handled = rig.editorState.zoomedSectionId != nil
        }

        #expect(swaps >= 1, "premise: the zoom out of the chapter ran first")
        #expect(rig.editorState.toastCenter.current?.message != Self.notFound,
                "the double-click on the § card while zoomed into its chapter showed the notice")
        let breakNow = try #require(try rig.blocks().filter(\.isPseudoSection).min { $0.sortOrder < $1.sortOrder })
        #expect(rig.editorState.zoomedSectionId == breakNow.id,
                """
                the double-click on the § card while zoomed into its chapter did not zoom into that § section \
                (zoomed: \(rig.editorState.zoomedSectionId ?? "nil"))
                """)
    }

    /// Item 2 (the Q4 run: zoom outs of 1.4-2.5 s and zoom ins up to 7 s on the twelve-chapter book with nothing on screen): a zoom that
    /// runs past the delay shows "Finishing the last change…" until it is done (UX contract §4.2, `DelayedProgressToast`).
    @Test("a zoom out that runs past the delay shows \"Finishing the last change…\" until it is done, then takes it down")
    func slowZoomOutShowsTheWorkingSign() async throws {
        let savedDelay = DelayedProgressToast.defaultDelay
        DelayedProgressToast.defaultDelay = .milliseconds(100)
        defer { DelayedProgressToast.defaultDelay = savedDelay }
        let rig = try rig()
        let chapter = try #require(rig.editorState.sections.first { $0.title == "Impact on Language" }, "set-up: the chapter card")
        let target = try zoom(rig, into: chapter.id, mode: .full)
        let page = Page(raw: rig.editorState.markdownZoomInText(target))
        page.swapDelay = .milliseconds(600)
        var signDuringSwap: String?
        page.onSwap = { _ in signDuringSwap = rig.editorState.toastCenter.current?.message }
        rig.editorState.transitionHolds.testMarkdownPage = { script in await page.answer(script) }

        #expect(await rig.editorState.zoomOutCarried(restoreScrollToSectionId: nil))

        #expect(rig.editorState.zoomedSectionId == nil, "premise: the zoom out ran")
        #expect(signDuringSwap == DelayedProgressToast.finishingMessage,
                "a zoom out still running after the delay showed no working sign (toast: \(signDuringSwap ?? "none"))")
        #expect(rig.editorState.toastCenter.current?.message != DelayedProgressToast.finishingMessage,
                "the working sign stayed up after the zoom out was done")
    }
}

extension MarkdownIdleBackupReadTests {

    // MARK: C1 (acceptance condition): the reported shape, two § under one chapter, the SECOND card stale

    /// Two § sections under "## Impact on Language" whose text is the same: nothing but the place tells them apart. (Every § card's
    /// title is "§", `Block.outlineTitle`, so § cards never have distinct titles; the two variants differ in the sections' text.)
    private static let bookWithIdenticalSections = """
    # Chapter One

    One body.

    ## Impact on Language

    P1 opens the chapter.

    <!-- ::break:: -->

    The same words in each part.

    <!-- ::break:: -->

    The same words in each part.

    # Recognition

    P7 is in the next chapter.[^1]

    # Notes

    [^1]: The note.
    """

    /// The § rows now, top to bottom.
    private func breakRows(_ rig: TransitionRig) throws -> [Block] {
        try rig.blocks().filter(\.isPseudoSection).sorted { $0.sortOrder < $1.sortOrder }
    }

    /// Markdown, zoomed into "Impact on Language", a zoom out (a scripted page; its save gives the § rows new ids) and the Outline read
    /// again. Returns the SECOND § card as it was before the zoom out (its id now stale).
    private func zoomOutLeavingSecondCardStale(_ rig: TransitionRig, book: String) async throws -> SectionViewModel {
        let staleCards = rig.editorState.sections.filter(\.isPseudoSection).sorted { $0.sortOrder < $1.sortOrder }
        #expect(staleCards.count == 2, "set-up: two § cards under one chapter")
        let staleSecond = try #require(staleCards.last)
        let chapter = try #require(rig.editorState.sections.first { $0.title == "Impact on Language" }, "set-up: the chapter card")
        let target = try zoom(rig, into: chapter.id, mode: .full)
        let page = Page(raw: rig.editorState.markdownZoomInText(target))
        page.onSwap = { _ in page.raw = book }   // the zoom out swapped the whole book in; the zoom in begins on it
        rig.editorState.transitionHolds.testMarkdownPage = { script in await page.answer(script) }
        #expect(await rig.editorState.zoomOutCarried(restoreScrollToSectionId: nil), "set-up: the zoom out ran")
        #expect(try !breakRows(rig).contains { $0.id == staleSecond.id }, "premise: the zoom out's save gave the second § row a new id")
        rig.editorState.sections = []   // the Outline is read again: the stale card leaves it
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        return staleSecond
    }

    @Test("C1a: two § under one chapter: after the chapter's zoom out, a double-click on the stale SECOND § card zooms to the second §",
          arguments: [false, true])
    func secondSectionCardUnderOneChapterAfterZoomOutIsFound(identicalSections: Bool) async throws {
        let book = identicalSections ? Self.bookWithIdenticalSections : Self.book
        let rig = try TransitionRig(markdown: book)
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        rig.editorState.editorMode = .source
        let staleSecond = try await zoomOutLeavingSecondCardStale(rig, book: book)
        let breaks = try breakRows(rig)

        _ = await rig.editorState.zoomToSectionCarried(staleSecond.id, mode: .shallow)

        #expect(rig.editorState.toastCenter.current?.message != Self.notFound, "the double-click on the second § card showed the notice")
        #expect(rig.editorState.zoomedSectionId != breaks.first?.id, "the double-click on the second § card zoomed to the first §")
        #expect(rig.editorState.zoomedSectionId == breaks.last?.id,
                "the double-click on the second § card did not zoom to the second § (zoomed: \(rig.editorState.zoomedSectionId ?? "nil"))")
    }

    @Test("C1b: two § under one chapter: Delete Section from the stale SECOND § card deletes the second § section, the first stays",
          arguments: [false, true])
    func deleteFromStaleSectionCardDeletesThatSection(identicalSections: Bool) async throws {
        let book = identicalSections ? Self.bookWithIdenticalSections : Self.book
        let rig = try EditorFirstRig(markdown: book)
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        // The stale second card: the chapter's zoomed save (what its zoom out writes) gives the § rows new ids.
        let staleCards = rig.editorState.sections.filter(\.isPseudoSection).sorted { $0.sortOrder < $1.sortOrder }
        let staleSecond = try #require(staleCards.count == 2 ? staleCards.last : nil, "set-up: two § cards under one chapter")
        let chapter = try #require(rig.editorState.sections.first { $0.title == "Impact on Language" }, "set-up: the chapter card")
        let target = try #require(try rig.editorState.buildZoomInTarget(sectionId: chapter.id, mode: .full, db: rig.db, pid: rig.pid))
        rig.editorState.editorMode = .source
        rig.editorState.zoomedSectionId = chapter.id
        rig.editorState.zoomedSectionIds = target.descendantIds
        rig.editorState.zoomedBlockRange = target.range
        rig.editorState.flushContentToDatabase(   // the zoomed range write the zoom out's save runs
            overrideContent: MarkdownLeaderMap.recordText(fromRaw: rig.editorState.markdownZoomInText(target)))
        rig.editorState.zoomedSectionId = nil
        rig.editorState.zoomedSectionIds = nil
        rig.editorState.zoomedBlockRange = nil
        rig.editorState.editorMode = .wysiwyg
        let breaks = try rig.blocks().filter(\.isPseudoSection).sorted { $0.sortOrder < $1.sortOrder }
        #expect(breaks.count == 2 && !breaks.contains { $0.id == staleSecond.id }, "premise: the § rows have new ids")
        let (first, second) = (breaks[0], breaks[1])
        let firstSection = try #require(try rig.db.sectionBlockIds(rootId: first.id, projectId: rig.pid))
        let secondSection = try #require(try rig.db.sectionBlockIds(rootId: second.id, projectId: rig.pid))
        try rig.setReply(.init(removedLeaderIds: [first.id]), forRoot: first.id)
        try rig.setReply(.init(removedLeaderIds: [second.id]), forRoot: second.id)

        let deleted = await rig.controller.performSectionDelete(rootId: staleSecond.id)
        #expect(deleted == .performed, "Delete Section from the stale second § card did not run")
        if let entry = rig.unifiedUndo.undoStack.last { await rig.settle(entry.id) }

        let remaining = Set(try rig.blocks().map(\.id))
        #expect(Set(firstSection).isSubset(of: remaining), "Delete Section removed the first § section")
        #expect(remaining.isDisjoint(with: secondSection), "Delete Section did not remove the second § section")
    }

    @Test("a single click on a § card straight after the zoom out of its chapter scrolls to that § section (the shared card lookup)")
    func sectionCardClickRightAfterChapterZoomOutScrollsToIt() async throws {
        let rig = try rig()
        let staleBreak = try await staleBreakCardAfterChapterZoomOut(rig)
        let breakNow = try #require(
            try rig.blocks().filter(\.isPseudoSection).min { $0.sortOrder < $1.sortOrder }, "set-up: the § rows")

        rig.editorState.scrollToOutlineCard(staleBreak.id)

        #expect(rig.editorState.scrollToBlockId == breakNow.id,
                "the click on the § card straight after the zoom out scrolled to an id with no row (\(rig.editorState.scrollToBlockId ?? "nil"))")
    }
}
