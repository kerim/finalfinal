//
//  EditorViewState+LiveSave.swift
//  final final
//
//  Feedback round 3 (break-zoom-notes; the doubled book). The user's session, 16:00:52-16:00:53 IST: zoomed into a § section in Markdown,
//  the idle backup's live save (`flushLiveContentToDatabase`) ran as they switched to Rich Text, its read came back with the WHOLE book,
//  and the zoomed branch of `flushContentToDatabase` wrote that whole book over the § section's rows: a second copy of the book, Notes and
//  Bibliography included. The judge's ruling, here and in `flushLiveContentToDatabase`:
//    A1  the zoom range takes only a read the page marks as zoomed and Rich Text (`WholeWriteReadMarks`), checked after the read;
//    A2  in Markdown the save takes the Markdown text and never the Rich Text page's (`liveSaveRead`, and the set-aside in the flush);
//    A3  Save Version and export are held until a switch or zoom ends and then save (`liveSaveForCommand`); the idle backup skips the
//        tick (AutoBackupService);
//    A4  every refusal is one `[LiveSave] refused` line in the persisted log.
//  And item B (the false "could not be found" notice): `resolveOutlineCardId`, the one lookup every Outline card press makes.
//

import Foundation
import WebKit

/// Item B: where a § card was in an Outline reading and what it was called (`TransitionHoldState.knownBreakCards`).
struct OutlineCardIdentity: Equatable {
    let sortOrder: Double
    let title: String
    /// Its place among the § cards with the same title, top to bottom.
    let ordinal: Int
}

/// Who asked for a live save: named in the refusal's log line.
enum LiveSaveCaller: String {
    case idleBackup = "idle backup"
    case saveVersion = "Save Version"
    case export = "export"
    case structuralFlush = "structural flush"
    case quickUndoFallback = "quick undo fallback"
    case other = "live save"
}

extension EditorViewState {
    /// True while a switch between Rich Text and Markdown or a zoom is running (or the Markdown page of a switch is not mounted yet): a
    /// live save then cannot know which page holds the document, nor which rows the text belongs to.
    var liveSaveMustWait: Bool {
        contentState == .editorTransition || contentState == .zoomTransition || transitionHolds.switchRunning
            || transitionHolds.zoomRunning || markdownPageLoading
    }

    /// Why a live save's read must not be written (nil: it may). The read was made in `modeAtRead`, at zoom epoch `epochAtRead`, zoomed
    /// or not; `marks` are what the page said about it (nil: not marked).
    func liveSaveReadRefusal(
        modeAtRead: EditorMode, epochAtRead: Int, zoomedAtRead: Bool, marks: WholeWriteReadMarks?, readLength: Int?
    ) -> String? {
        if editorMode != modeAtRead || zoomEpoch != epochAtRead || (zoomedBlockRange != nil) != zoomedAtRead {
            return "the mode or the zoom changed while the page was read"
        }
        if liveSaveMustWait { return "a switch or zoom started while the page was read" }
        guard editorMode == .wysiwyg, readLength != nil else { return nil }   // Markdown: the flush sets a Rich Text read aside (A2)
        if zoomedBlockRange != nil {
            guard let marks, marks.zoomed, marks.richText else {
                let shown = marks.map { "zoomed=\($0.zoomed) richText=\($0.richText)" } ?? "none"
                return "the read is not marked as the zoomed Rich Text page (marks: \(shown))"
            }
        } else if marks?.zoomed == true {
            return "the page says it is zoomed while the editor is not"
        }
        return nil
    }

    /// A4: one line in the persisted log for a refused live save.
    func noteLiveSaveRefused(caller: LiveSaveCaller, readLength: Int?, reason: String) {
        let mode = editorMode == .source ? "markdown" : "rich text"
        let zoom = zoomedBlockRange != nil ? "zoomed" : (zoomedSectionId != nil ? "zoom starting" : "not zoomed")
        DebugLog.alwaysPersisted(
            "[LiveSave] refused caller=\(caller.rawValue) mode=\(mode) zoom=\(zoom) readLength=\(readLength.map(String.init) ?? "none") "
                + "reason=\(reason)")
    }

    /// The read a live save makes, in the editor that is on screen: in Markdown the Markdown page's own text (`getContentRaw`, anchors
    /// stripped), never the Rich Text page; in Rich Text the page's marked whole-write read (`fetchContentForWholeWrite`).
    func liveSaveRead() async -> String? {
        if editorMode == .source {
            guard let webView = lifecycleHost?.activeWebView(),
                  let raw = (try? await webView.evaluateJavaScript("window.FinalFinal.getContentRaw()")) as? String else { return nil }
            return MarkdownLeaderMap.recordText(fromRaw: raw)
        }
        return await blockSyncService?.fetchContentForWholeWrite()
    }

    /// Waits (bounded by `transitionIdleWaitTimeout`) until no switch or zoom runs. Returns early when a close, quit or project switch
    /// begins.
    func waitUntilLiveSaveMayRun() async {
        let start = ContinuousClock.now
        while liveSaveMustWait, activeLifecycle == nil, ContinuousClock.now - start < Self.transitionIdleWaitTimeout {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A3: Save Version and export. Held until a switch or zoom has finished, then the live save of the editor on screen; never refused.
    /// A switch or zoom that starts between the wait and the read refuses the read (A1); the command then waits again (three times at
    /// most, then it goes on with the rows as they are).
    ///
    /// Returns the text the live save wrote (its read), or nil when it wrote Swift's copy or nothing. Round 4c (item A): in Rich Text the
    /// read is no longer adopted into `content`, so a caller that reads the text right after (Save Version's section sync) takes it here.
    @discardableResult
    func liveSaveForCommand(caller: LiveSaveCaller) async -> String? {
        for _ in 0..<3 {
            await waitUntilLiveSaveMayRun()
            var written: String?
            if await flushLiveContentToDatabase(caller: caller, onWrite: { written = $0 }, currentContent: { await self.liveSaveRead() }) {
                return written
            }
            guard liveSaveMustWait else { return nil }   // refused for another reason: nothing better to write
        }
        return nil
    }

    // MARK: - B: the Outline card a press was made on

    /// The section an Outline card press acts on (item B). The card's own id while its row exists. Otherwise the card is stale: a zoomed
    /// save gave the § rows inside its range new ids (only the zoom root keeps its id) and the Outline had not been read again when the
    /// card was pressed (the session's "[Zoom] zoomToSection(C9D8394D-…) aborted: block missing"). The section is then found in the rows
    /// the next Outline reading shows: the same kind and title at the card's sort position, else the same kind and title at the same
    /// place among the cards of that title. Nil when neither matches (the caller shows its notice).
    func resolveOutlineCardId(_ id: String) -> String? {
        guard let db = projectDatabase, let pid = currentProjectId else { return id }
        let found: Block?? = try? db.fetchBlock(id: id)
        if case .some(.some) = found { return id }
        // Only a § card is found again: a heading keeps its id through a zoomed save (the save binds headings by title), so a heading
        // card whose row is gone is a section that is really gone. The card is the one the latest reading shows, or one an earlier
        // reading showed (a newer reading has already dropped the stale card: the session's R4 shape, a § card pressed while zoomed into
        // its chapter, where the zoom out that runs first re-ids the § rows and the Outline is read again before the zoom in).
        guard let card = transitionHolds.knownBreakCards[id], let rows = try? db.fetchOutlineBlocks(projectId: pid) else { return nil }
        let fresh = rows.map { SectionViewModel(from: $0) }.filter { $0.isPseudoSection && $0.title == card.title }
            .sorted { $0.sortOrder < $1.sortOrder }
        if let atPlace = fresh.first(where: { $0.sortOrder == card.sortOrder }) { return atPlace.id }
        return card.ordinal < fresh.count ? fresh[card.ordinal].id : nil
    }

    /// Records every § card of the Outline reading now in `sections` (`TransitionHoldState.knownBreakCards`): its place, its title and
    /// its place among the § cards of that title. Kept across readings, bounded.
    func rememberBreakCards() {
        let breaks = sections.filter(\.isPseudoSection).sorted { $0.sortOrder < $1.sortOrder }
        guard !breaks.isEmpty else { return }
        if transitionHolds.knownBreakCards.count > 2_000 { transitionHolds.knownBreakCards.removeAll() }
        var seenPerTitle: [String: Int] = [:]
        for card in breaks {
            let ordinal = seenPerTitle[card.title, default: 0]
            seenPerTitle[card.title] = ordinal + 1
            transitionHolds.knownBreakCards[card.id] = OutlineCardIdentity(sortOrder: card.sortOrder, title: card.title, ordinal: ordinal)
        }
    }

    /// True when a block row has this id.
    func outlineRowExists(_ id: String) -> Bool {
        guard let db = projectDatabase else { return false }
        let found: Block?? = try? db.fetchBlock(id: id)
        if case .some(.some) = found { return true }
        return false
    }

    // MARK: - Item 2: the working sign of a long zoom

    /// Runs a user zoom (in or out) with the app's working sign: "Finishing the last change…" (UX contract §4.2, the shared
    /// `DelayedProgressToast`) shows once the zoom has taken a second, and goes when it is done. Only the outermost zoom shows it (a zoom
    /// in can run a zoom out first).
    func withZoomWorkingSign<T>(_ body: () async -> T) async -> T {
        transitionHolds.zoomWorkingSignDepth += 1
        let sign = transitionHolds.zoomWorkingSignDepth == 1
            ? DelayedProgressToast(toastCenter: toastCenter, message: DelayedProgressToast.finishingMessage) : nil
        let result = await body()
        sign?.stop()
        transitionHolds.zoomWorkingSignDepth -= 1
        return result
    }

    /// A single click on an Outline card in Rich Text: scroll to its section (`ContentView.scrollToSection`), found through
    /// `resolveOutlineCardId`.
    func scrollToOutlineCard(_ id: String) {
        scrollToBlockId = resolveOutlineCardId(id) ?? id
    }
}
