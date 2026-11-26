//
//  MilkdownCoordinator+MessageHandlers.swift
//  final final
//
//  Citation search/resolution (Zotero CAYW picker), navigation, cursor/scroll
//  management, content sync, and polling for MilkdownEditor.Coordinator.
//  WKScriptMessageHandler dispatch lives in MilkdownCoordinator+MessageDispatch.swift.
//

import SwiftUI
import WebKit

extension MilkdownEditor.Coordinator {

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isEditorReady = true
        // UI-test-only (FF_UI_TESTING_CITATION_PREFILL=memoOff): a page created here runs without the citation memo, as the standby
        // page does (EditorPreloader). A skipped `if` otherwise.
        if TestMode.isUITestingCitationMemoOff { webView.evaluateJavaScript(CitationPrefillTestScripts.memoOff) { _, _ in } }
        applyPersistedToggleStates()
        batchInitialize()
        startPolling()

        // Push the effective CSL citation style (custom or bundled) before the citation
        // library, matching the citeproc engine's own dependency order: style, then items.
        pushCitationStyle()

        // Push cached citation library to editor (ensures citations format correctly
        // when switching from CodeMirror where CSL items were fetched)
        pushCachedCitationLibrary()

        // Notify parent that WebView is ready (for find operations) -- gated on the JS-side
        // editor instance actually existing and being mounted, not just page load (see
        // notifyWebViewReadyWhenEditorReady's doc comment).
        notifyWebViewReadyWhenEditorReady(webView)
    }

    /// Push the effective CSL citation style (custom, if configured and valid, else bundled
    /// Chicago) to the editor's citeproc engine. Called at both webview-ready paths below
    /// (before `pushCachedCitationLibrary()`) AND from the `.citationStyleChanged` observer
    /// (`MilkdownCoordinator+NotificationObservers.swift`) whenever the Export preferences
    /// toggle or path changes.
    ///
    /// Always reads and pushes `effectiveCSLStylePath`'s current value, even when it resolves
    /// to the bundled default -- no Swift-side "skip if it's just the bundled style" or "already
    /// pushed" flag. Reverting the toggle off after a custom style was active needs the bundled
    /// style pushed explicitly, or the live editor keeps rendering citations in the old custom
    /// style until the app relaunches, and a Swift-side flag could go stale after a Settings
    /// change or a failed push.
    ///
    /// The skipping happens in the page instead: `CiteprocEngine.setStyle` compares the pushed
    /// text with the style the engine is actually running and returns without rebuilding when
    /// they are identical (rebuilding from the ~160 KB style takes about a second). A fresh page
    /// already runs the bundled style, and `EditorPreloader` gives its standby page the current
    /// style when that page finishes loading (and again when the style changes), so on a claimed
    /// spare this push is normally free. A page holding a different style still rebuilds.
    func pushCitationStyle() {
        guard let path = ExportSettingsManager.shared.settings.effectiveCSLStylePath,
              let styleXML = try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8) else {
            DebugLog.log(.zotero, "[MilkdownEditor] Could not read CSL style file to push to editor")
            return
        }
        setCitationStyle(styleXML)
    }

    /// Push cached CSL items from ZoteroService to the editor's citeproc engine
    func pushCachedCitationLibrary() {
        let zotero = ZoteroService.shared
        let cachedJSON = zotero.cachedItemsJSON()

        // Only push if there are cached items
        if cachedJSON != "[]" {
            DebugLog.log(.zotero, "[MilkdownEditor] Pushing \(zotero.cachedItems.count) cached CSL items to editor")
            setCitationLibrary(cachedJSON)
        }
    }

    /// Called when using a preloaded WebView (navigation already finished)
    func handlePreloadedView() {
        isEditorReady = true
        applyPersistedToggleStates()
        batchInitialize()
        startPolling()
        pushCitationStyle()
        pushCachedCitationLibrary()

        // Notify parent that WebView is ready (for find operations) -- same editor-ready gate
        // as didFinish above: a preloaded view's page load finished long before this moment,
        // but that says nothing about whether main.ts's async Editor.make().create() has too.
        if let webView = webView {
            notifyWebViewReadyWhenEditorReady(webView)
        }
    }

    /// Fires `onWebViewReady` only once the Milkdown editor instance exists AND its view DOM
    /// has been parented into `#editor` (window.FinalFinal.isEditorReady()). Both `didFinish`
    /// and EditorPreloader's `.ready` state signal page load, which happens well before
    /// `initEditor()`'s awaited `Editor.make().create()` resolves -- see main.ts. Firing
    /// `onWebViewReady` (and therefore the first `setContentWithBlockIds` push, see
    /// ContentView+EditorPresentation.swift) before that resolves is exactly what let a
    /// freshly-opened document's content get stashed and then silently dropped by a dead
    /// replay guard (t-18576cf7's root cause).
    ///
    /// Polls every 50ms up to 3s, then fires regardless (better a possible race than a
    /// permanently-unresponsive editor). `hasNotifiedWebViewReady` makes this fire-once: both
    /// call sites above can call in, and the timeout branch can never fire after a success
    /// already has (or vice versa). `isCleanedUp` plus the `self.webView === webView` identity
    /// check stop an in-flight poll from calling back into a torn-down/re-mounted coordinator;
    /// `cleanup()` also sets `hasNotifiedWebViewReady = true` for the same reason.
    func notifyWebViewReadyWhenEditorReady(_ webView: WKWebView, attempt: Int = 0) {
        guard !hasNotifiedWebViewReady, !isCleanedUp else { return }
        guard self.webView === webView else { return } // torn down / re-mounted since this was scheduled
        if attempt >= 60 { // 60 x 50ms = 3s
            hasNotifiedWebViewReady = true
            DebugLog.log(.lifecycle,
                "[MilkdownEditor] editor-ready gate timed out after 3s -- firing onWebViewReady regardless")
            onWebViewReady?(webView)
            return
        }
        editorReadyProbe(webView) { [weak self] ready in
            guard let self, !self.hasNotifiedWebViewReady, !self.isCleanedUp else { return }
            if ready {
                self.hasNotifiedWebViewReady = true
                DebugLog.log(.editor, "[MilkdownEditor] editor-ready gate satisfied at attempt \(attempt)")
                self.logCitationCacheSizeForUITesting(webView)
                self.onWebViewReady?(webView)
            } else {
                // [weak webView] (M13): a strong `webView` ref carried through this scheduled
                // closure would otherwise keep a torn-down WKWebView's content process alive
                // for up to 3s past dismantleNSView -- the `self.webView === webView` identity
                // guard above already stops this poll from ACTING on a stale webView, but does
                // nothing about the closure itself still RETAINING one via this capture.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak webView] in
                    guard let self, let webView else { return }
                    self.notifyWebViewReadyWhenEditorReady(webView, attempt: attempt + 1)
                }
            }
        }
    }

    /// e2e evidence hook (ui-test-webkit-storage-clear task): logs the citation cache's size
    /// (`window.FinalFinal.getCitationCount()`) at the exact moment `notifyWebViewReadyWhenEditorReady`
    /// confirms the editor is ready -- which is guaranteed to be AFTER `restoreCitationLibrary()`
    /// (citation-search.ts) has already run during Milkdown's `initEditor()` (main.ts sets
    /// `isEditorReady()`'s backing flag only after that restore, never before -- see
    /// AppDelegate.applicationWillFinishLaunching's WKWebsiteDataStore-clear comment for why that
    /// ordering matters). "0" here means the localStorage cache genuinely came back empty (the
    /// WebKit clear worked); a positive count means it carried over from a previous launch.
    ///
    /// `.lifecycle`-gated (enabled by default) and only evaluated under `TestMode.isUITesting`,
    /// so this adds no work to a normal launch -- purely a UI-test-only observability seam, not a
    /// behavior change.
    func logCitationCacheSizeForUITesting(_ webView: WKWebView) {
        guard TestMode.isUITesting else { return }
        webView.evaluateJavaScript("window.FinalFinal.getCitationCount()") { result, _ in
            let count = (result as? NSNumber)?.intValue ?? -1
            DebugLog.log(.lifecycle, "[MilkdownEditor] citation cache size at editor-ready: \(count)")
        }
    }

    /// Mount-flash fix, redesign after review round: releases the `.mount` cloak
    /// (`beginCloak`/`endCloak`, below) for `MilkdownEditor.makeNSView`'s CLAIMED-preloaded
    /// branch specifically. That branch cannot rely on `initEditor()`'s own one-shot
    /// `paintComplete` post (the fresh-WebView branch's release mechanism, main.ts): mount
    /// work runs during preload, fully detached from any window and BEFORE
    /// `registerMilkdownMessageHandlers` has ever wired up a `paintComplete` handler --
    /// `EditorPreloader` registers only `"errorHandler"` during preload; every other handler,
    /// `paintComplete` included, is only (re-)registered AT CLAIM TIME, in `makeNSView`, before
    /// this poll ever starts. So in the common case -- mount finishes before the view is ever
    /// claimed -- that one-shot post already fired (or, since no handler existed yet, silently
    /// no-opped) well before any coordinator existed to receive it, and nothing will ever
    /// re-send it.
    ///
    /// Instead, this polls the SAME `window.FinalFinal.isEditorReady()` signal
    /// `notifyWebViewReadyWhenEditorReady` above already uses (the same test-overridable
    /// `editorReadyProbe`), independently of that function's own `hasNotifiedWebViewReady`
    /// fire-once state -- a different concern, deliberately not conflated with this one. The
    /// moment it reports ready (near-instant if mount already finished off-screen; correctly
    /// delayed if it's still in flight), this explicitly invokes
    /// `window.FinalFinal.signalMountPaintComplete()` -- a JS function that exists
    /// specifically for this on-demand case (api-content.ts) and performs the exact same
    /// double-RAF + micro-scroll + `paintComplete` post `initEditor()`'s own auto-fire does,
    /// except guaranteed to reach a `paintComplete` handler that's already registered by the
    /// time this call can ever run.
    ///
    /// Bounded to the same 50ms/3s cadence as `notifyWebViewReadyWhenEditorReady` as a
    /// poll-count backstop, but in practice the `.mount` cloak's own fallback timer
    /// (`beginCloak`'s doc comment) is what actually bounds worst-case invisibility -- this
    /// poll also naturally stops once `token` is no longer in `outstandingCloaks` (already
    /// released, most likely by that fallback, or by `initEditor()`'s own auto-fire winning
    /// the race if mount finished DURING this poll rather than before it started).
    func pollMountCloakReleaseForClaimedView(token: Int, attempt: Int = 0) {
        guard outstandingCloaks.contains(token), !isCleanedUp, let webView else { return }
        if attempt >= 60 { // 60 x 50ms = 3s -- beginCloak's own fallback is the real backstop
            DebugLog.log(.editor,
                "[MilkdownEditor] pollMountCloakReleaseForClaimedView: gave up polling for token \(token) after 3s, relying on cloak fallback")
            return
        }
        editorReadyProbe(webView) { [weak self] ready in
            guard let self, self.outstandingCloaks.contains(token), !self.isCleanedUp, self.webView === webView else { return }
            if ready {
                webView.evaluateJavaScript("window.FinalFinal.signalMountPaintComplete()") { _, error in
                    if let error {
                        DebugLog.log(.editor,
                            "[MilkdownEditor] signalMountPaintComplete() call failed: \(error.localizedDescription) "
                            + "-- cloak token \(token) will release via its own fallback timer")
                    }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak webView] in
                    guard let self, let webView else { return }
                    self.pollMountCloakReleaseForClaimedView(token: token, attempt: attempt + 1)
                }
            }
        }
    }

    /// Batch initialization - sends all setup data in a single JS call
    func batchInitialize() {
        guard let webView else { return }

        let content = contentBinding.wrappedValue
        let theme = ThemeManager.shared.cssVariables
        let cursor = cursorPositionToRestoreBinding.wrappedValue

        DebugLog.log(.editor, "[MilkdownEditor] batchInitialize: content length=\(content.count)")

        // First check if window.FinalFinal exists
        webView.evaluateJavaScript("typeof window.FinalFinal") { [weak self] result, error in
            guard let self else { return }

            if let error {
                DebugLog.log(.editor, "[MilkdownEditor] FinalFinal check failed: \(error.localizedDescription)")
            } else {
                DebugLog.log(.editor, "[MilkdownEditor] FinalFinal type: \(result ?? "nil")")
            }

            // If FinalFinal doesn't exist yet, schedule retry
            if result as? String != "object" {
                DebugLog.log(.editor, "[MilkdownEditor] FinalFinal not ready, scheduling retry in 100ms")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    self.batchInitialize()
                }
                return
            }

            // `window.FinalFinal` itself is assigned synchronously at module top-level, well
            // before main.ts's async `initEditor()` -> `Editor.make().create()` actually
            // resolves and mounts the editor (see notifyWebViewReadyWhenEditorReady's doc
            // comment) -- so the check above alone does NOT mean it's safe to push real
            // content. Probe real mount status via the SAME signal that gate uses, before
            // deciding (MF1 fix): pushing real content pre-mount used to route through
            // api-modes.ts's initialize() -> setContent()'s no-instance branch, which stashes
            // into the legacy `currentContent` slot instead of `pendingBlockContent` and gets
            // replayed via a full re-parse that mints fresh temporary block IDs.
            self.editorReadyProbe(webView) { editorMounted in
                self.performBatchInitialize(content: content, theme: theme, cursor: cursor, editorMounted: editorMounted)
            }
        }
    }

    /// Pure decision extracted for direct unit-testability (MF1, see
    /// MilkdownEditorReadyGateTests.swift). Real content must never be pushed via
    /// `initialize()` before the editor is mounted -- doing so lands it in the JS side's
    /// legacy `currentContent` stash instead of the block-ID-preserving `pendingBlockContent`
    /// one -- nor while `onWebViewReady` is already mid-push (isResettingContent).
    static func effectiveBatchInitContent(content: String, isResettingContent: Bool, editorMounted: Bool) -> String {
        (isResettingContent || !editorMounted) ? "" : content
    }

    /// Actually perform the batch initialization after verifying FinalFinal exists.
    /// - Parameter editorMounted: whether `window.FinalFinal.isEditorReady()` reported the JS
    ///   editor instance as mounted at the moment `batchInitialize()` probed it -- see
    ///   `effectiveBatchInitContent` for the decision this drives.
    func performBatchInitialize(content: String, theme: String, cursor: CursorPosition?, editorMounted: Bool) {
        guard let webView else { return }

        // Skip content here whenever the editor isn't mounted yet OR isResettingContent is
        // true (onWebViewReady is already mid-push via setContentWithBlockIds() -- see that
        // closure in ContentView+EditorPresentation.swift, which includes image metadata like
        // width/caption that initialize() would otherwise race).
        //
        // MF1: editorMounted must be checked DIRECTLY, not inferred from isResettingContent.
        // isResettingContent only flips true INSIDE onWebViewReady, which now itself waits on
        // the same mount signal (notifyWebViewReadyWhenEditorReady) -- so by the time THIS
        // method runs, isResettingContent can still be false even though onWebViewReady hasn't
        // fired yet and the editor isn't mounted. Treating that as "safe to push" was the
        // actual bug: it let real content reach window.FinalFinal.initialize() before mount.
        let effectiveContent = Self.effectiveBatchInitContent(
            content: content,
            isResettingContent: isResettingContentBinding.wrappedValue,
            editorMounted: editorMounted)

        // Always set lastPushedContent to the REAL content (not empty), so that
        // shouldPushContent() doesn't trigger a redundant push from updateNSView.
        lastPushedContent = content
        lastPushTime = Date()

        // Use cursorIsVisible to decide restore strategy:
        // - Cursor NOT visible (scrolled away or never clicked) + has topLine → restore scroll position
        // - Cursor IS visible → restore cursor + center on it
        let useScrollRestore = cursor.map { !$0.cursorIsVisible && $0.topLine > 1.0 } ?? false

        if let pos = cursor {
            DebugLog.log(.editor,
                "[CURSOR-SYNC] MW.batchInit: line=\(pos.line) col=\(pos.column) visible=\(pos.cursorIsVisible) scroll=\(useScrollRestore)")
        } else {
            DebugLog.log(.editor, "[CURSOR-SYNC] MW.batchInit: cursor=nil")
        }

        DebugLog.log(.editor,
            "[batchInit] isResetting=\(isResettingContentBinding.wrappedValue) editorMounted=\(editorMounted) " +
            "content=\(content.count) effective=\(effectiveContent.count)")

        // Build options dictionary for JSON encoding
        // Using JSON instead of template literals handles ALL special characters safely
        var options: [String: Any] = [
            "content": effectiveContent,
            "theme": theme
        ]
        if let pos = cursor, !useScrollRestore {
            options["cursorPosition"] = ["line": pos.line, "column": pos.column]
        } else {
            // Don't pass cursor — prevents setCursorPosition(1,0) + scrollCursorToCenter
            DebugLog.log(.editor, "[CURSOR-SYNC] MW.batchInit: DROPPING cursor (useScrollRestore=true), will scrollToLine instead")
            options["cursorPosition"] = NSNull()
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: options),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            DebugLog.log(.editor, "[MilkdownEditor] Failed to encode options as JSON")
            return
        }

        DebugLog.log(.editor, "[MilkdownEditor] Initialize with content length: \(content.count) chars")

        // t-784ff3aa fix round: UI-test-only artificial delay on the web layer's own
        // Escape-report path (see `TestMode.uiTestingEscapeReportDelayMilliseconds`'s doc
        // comment and `web/shared/escape-ladder.ts`'s `setTestEscapeReportDelayMs`) -- this is
        // what `EscapeLadderE2ETests.swift`'s timing-independence proof test sets, to prove the
        // native ladder never fires while a web-owned popup is genuinely open, no matter how
        // slow the web layer's own report turns out to be. A no-op call (`?.()`, guarding
        // against a build with a stale/pre-fix web bundle) whenever the flag is unset -- which
        // is always true outside that one test.
        let escapeReportDelayMs = TestMode.uiTestingEscapeReportDelayMilliseconds
        if escapeReportDelayMs > 0 {
            webView.evaluateJavaScript("window.FinalFinal.__testSetEscapeReportDelayMs?.(\(escapeReportDelayMs))") { _, error in
                if let error {
                    DebugLog.log(.editor, "[MilkdownEditor] __testSetEscapeReportDelayMs failed: \(error.localizedDescription)")
                }
            }
        }

        // Pass JSON directly - JSON is valid JavaScript object literal syntax
        let script = "window.FinalFinal.initialize(\(jsonString))"

        webView.evaluateJavaScript(script) { [weak self] _, error in
            if let error {
                DebugLog.log(.editor, "[MilkdownEditor] Initialize error: \(error.localizedDescription)")
                // Check if it's a parsing error by trying to set empty content
                webView.evaluateJavaScript("window.FinalFinal.setContent('')") { _, err2 in
                    if let err2 {
                        DebugLog.log(.editor, "[MilkdownEditor] Even empty setContent failed: \(err2.localizedDescription)")
                    } else {
                        DebugLog.log(.editor, "[MilkdownEditor] Empty setContent worked - content may have parse issue")
                    }
                }
                // DEFENSIVE: If initialization failed, mark editor as NOT ready
                // so polling won't try to read from broken editor
                self?.isEditorReady = false
            } else {
                DebugLog.log(.editor, "[MilkdownEditor] Initialize successful")
            }
            // Only clear cursor binding if we actually pushed content.
            // When isResettingContent is true, content was skipped and cursor
            // will be restored after setContentWithBlockIds() via restoreCursorPositionIfNeeded().
            if !effectiveContent.isEmpty {
                // Restore scroll position when cursor is not visible (only if content was pushed)
                if useScrollRestore, let topLine = cursor?.topLine, topLine > 1.0 {
                    self?.scrollToLine(topLine)
                }

                self?.cursorPositionToRestoreBinding.wrappedValue = nil
            }
        }
    }

    /// Focus the editor so user can start typing immediately
    func focusEditor() {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.focus()") { _, _ in }
    }

    func restoreCursorPositionIfNeeded() {
        guard let position = cursorPositionToRestoreBinding.wrappedValue else {
            DebugLog.log(.editor, "[CURSOR-SYNC] restoreCursorIfNeeded: no cursor binding, skipping")
            return
        }
        // Idempotence guard: the clear below is asynchronous (moved off the view-update
        // pass, where it was provably not persisting -- see the async dispatch just below),
        // which opens a small gap where a subsequent content-reset cycle can observe this
        // same still-set binding and re-enter this function before the clear lands. Without
        // this guard that replays the identical stale position a second (or Nth) time.
        guard position != consumedCursorRestore else {
            DebugLog.log(.editor, "[CURSOR-SYNC] restoreCursorIfNeeded: already consumed this position, skipping")
            return
        }
        consumedCursorRestore = position
        // Clearing synchronously inside updateNSView (a SwiftUI view-update pass) was provably
        // not persisting -- the same stale value kept getting replayed on every subsequent
        // content-reset cycle. Move the write off that pass.
        DispatchQueue.main.async { [weak self] in
            self?.cursorPositionToRestoreBinding.wrappedValue = nil
        }

        let useScrollRestore = !position.cursorIsVisible && position.topLine > 1.0

        DebugLog.log(.editor,
            "[CURSOR-SYNC] restoreCursor: line=\(position.line) col=\(position.column) scrollRestore=\(useScrollRestore)")

        if useScrollRestore {
            // Cursor not visible — restore scroll position only
            DebugLog.log(.editor, "[CURSOR-SYNC] restoreCursorIfNeeded: scrollToLine=\(position.topLine)")
            scrollToLine(position.topLine)
        } else if position.line != 1 || position.column != 0 {
            // Cursor was placed and is visible — set cursor and center on it
            DebugLog.log(.editor, "[CURSOR-SYNC] restoreCursorIfNeeded: restoring line=\(position.line) col=\(position.column)")
            cursorRestoreWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                self?.setCursorPosition(position) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        self?.scrollCursorToCenter()
                    }
                }
            }
            cursorRestoreWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: workItem)
        }
        // Default cursor at top with scrollFraction 0 — do nothing
    }

    func scrollCursorToCenter() {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.scrollCursorToCenter()") { _, _ in }
    }

    func scrollToFraction(_ fraction: Double) {
        guard isEditorReady, let webView else { return }
        guard fraction.isFinite else { return }
        let clamped = max(0, min(1, fraction))
        webView.evaluateJavaScript("window.FinalFinal.scrollToFraction(\(clamped))") { _, _ in }
    }

    func scrollToLine(_ line: Double) {
        guard isEditorReady, let webView else { return }
        guard line > 0, line.isFinite else { return }
        webView.evaluateJavaScript("window.FinalFinal.scrollToLine(\(line))") { _, _ in }
    }

    /// Handle footnote navigation — find offset of target and scroll to it
    @MainActor
    func handleNavigateToFootnote(label: String, direction: String) {
        // Get current content from the binding to search for offset
        let content = contentBinding.wrappedValue

        if direction == "toDefinition" {
            // Find [^N]: definition in #Notes section
            let pattern = "[^\(label)]:"
            if let range = content.range(of: pattern) {
                let offset = content.distance(from: content.startIndex, to: range.lowerBound)
                scrollToOffset(offset)
            }
        } else if direction == "toReference" {
            // Find first [^N] reference in document body (not in #Notes)
            // Use regex to match [^N] but NOT [^N]:
            let pattern = "\\[\\^\(label)\\](?!:)"
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)) {
                let offset = match.range.location
                scrollToOffset(offset)
            }
        }
    }

    /// Handle CAYW citation picker request from web editor
    /// Opens Zotero's native citation picker, returns parsed citation + CSL items
    @MainActor
    func handleOpenCitationPicker(requestId: Int) async {
        guard let webView else {
            DebugLog.log(.zotero, "[MilkdownEditor] handleOpenCitationPicker: webView is nil")
            return
        }

        DebugLog.log(.zotero, "[MilkdownEditor] Opening CAYW picker, requestId: \(requestId)")

        // Pre-check: ping Zotero before opening the picker
        let isRunning = await ZoteroService.shared.ping()
        if !isRunning {
            CitationErrorPresenter.present(.notRunning, restoringFocusTo: webView, context: "MilkdownEditor Zotero alert dismiss")
            sendCitationPickerCancelled(webView: webView, requestId: requestId)
            return
        }

        do {
            // Call CAYW picker - this blocks until user selects references
            let (parsed, items) = try await ZoteroService.shared.openCAYWPicker()

            // Bring app back to foreground after Zotero picker closes
            NSApp.activate(ignoringOtherApps: true)

            DebugLog.log(.zotero, "[MilkdownEditor] CAYW returned citekeys: \(parsed.citekeys)")

            // Encode CSL items as JSON for web
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let itemsData = try encoder.encode(items)
            guard let itemsJSON = String(data: itemsData, encoding: .utf8) else {
                DebugLog.log(.zotero, "[MilkdownEditor] Failed to encode CSL items")
                sendCitationPickerCancelled(webView: webView, requestId: requestId)
                return
            }

            // Build callback data object
            let callbackData: [String: Any] = [
                "rawSyntax": parsed.rawSyntax,
                "citekeys": parsed.citekeys,
                "locators": parsed.locatorsJSON,
                "prefix": parsed.entries.first?.prefix ?? "",
                "suppressAuthor": parsed.entries.first?.suppressAuthor ?? false,
                "requestId": requestId
            ]

            guard let callbackJSON = try? JSONSerialization.data(withJSONObject: callbackData),
                  let callbackStr = String(data: callbackJSON, encoding: .utf8) else {
                DebugLog.log(.zotero, "[MilkdownEditor] Failed to encode callback data")
                sendCitationPickerCancelled(webView: webView, requestId: requestId)
                return
            }

            // Send both parsed data and CSL items to web editor
            let escapedCallback = callbackStr.escapedForJSTemplateLiteral
            let escapedItems = itemsJSON.escapedForJSTemplateLiteral

            let script = "window.FinalFinal.citationPickerCallback(JSON.parse(`\(escapedCallback)`), JSON.parse(`\(escapedItems)`))"
            webView.evaluateJavaScript(script) { _, error in
                if let error {
                    DebugLog.log(.zotero, "[MilkdownEditor] citationPickerCallback error: \(DebugLog.jsErrorSummary(error))")
                } else {
                    DebugLog.log(.zotero, "[MilkdownEditor] citationPickerCallback succeeded")
                }
            }
        } catch ZoteroError.userCancelled {
            // User cancelled - bring app back to foreground, no error
            NSApp.activate(ignoringOtherApps: true)
            DebugLog.log(.zotero, "[MilkdownEditor] CAYW cancelled by user")
            sendCitationPickerCancelled(webView: webView, requestId: requestId)
        } catch ZoteroError.notRunning {
            NSApp.activate(ignoringOtherApps: true)
            DebugLog.log(.zotero, "[MilkdownEditor] Zotero not running")
            CitationErrorPresenter.present(.connectionLost, restoringFocusTo: webView, context: "MilkdownEditor Zotero alert dismiss")
            sendCitationPickerCancelled(webView: webView, requestId: requestId)
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            DebugLog.log(.zotero, "[MilkdownEditor] CAYW error: \(error.localizedDescription)")
            CitationErrorPresenter.present(
                .failed(error.localizedDescription),
                restoringFocusTo: webView,
                context: "MilkdownEditor Zotero alert dismiss"
            )
            sendCitationPickerCancelled(webView: webView, requestId: requestId)
        }
    }

    /// Send citation picker cancelled to web editor
    @MainActor
    func sendCitationPickerCancelled(webView: WKWebView, requestId: Int) {
        webView.evaluateJavaScript("window.FinalFinal.citationPickerCancelled(\(requestId))") { _, _ in }
    }

    /// Handle lazy citation resolution request from web editor
    /// Fetches CSL-JSON for unresolved citekeys and pushes back to editor
    @MainActor
    func handleResolveCitekeys(_ citekeys: [String]) async {
        guard let webView, isEditorReady else {
            DebugLog.log(.zotero, "[MilkdownEditor] handleResolveCitekeys: webView or editor not ready")
            return
        }

        guard !citekeys.isEmpty else { return }

        DebugLog.log(.zotero, "[MilkdownEditor] Resolving \(citekeys.count) citekeys: \(citekeys)")

        do {
            // Fetch CSL items from Zotero via BBT
            let items = try await ZoteroService.shared.fetchItemsForCitekeys(citekeys)

            guard !items.isEmpty else {
                DebugLog.log(.zotero, "[MilkdownEditor] No items found for citekeys")
                return
            }

            DebugLog.log(.zotero, "[MilkdownEditor] Resolved \(items.count) items")

            // Encode as JSON
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(items)
            guard let json = String(data: data, encoding: .utf8) else {
                DebugLog.log(.zotero, "[MilkdownEditor] Failed to encode items as JSON")
                return
            }

            // Push items to editor
            addCitationItems(json)
        } catch ZoteroError.notRunning {
            DebugLog.log(.zotero, "[MilkdownEditor] Zotero not running - cannot resolve citekeys")
            // Confirm with a real ping before alerting (isConnected defaults to false at launch)
            let actuallyDown = !(await ZoteroService.shared.ping())
            if actuallyDown {
                CitationErrorPresenter.presentThrottled(.notRunning, restoringFocusTo: webView, context: "MilkdownEditor Zotero alert dismiss")
            }
        } catch {
            DebugLog.log(.zotero, "[MilkdownEditor] Failed to resolve citekeys: \(error.localizedDescription)")
            // Don't show "Zotero not running" for decoding/format errors
        }
    }

    /// Push citation items to editor without replacing existing library
    @MainActor
    func addCitationItems(_ itemsJSON: String) {
        guard isEditorReady, let webView else { return }
        let escaped = itemsJSON.escapedForJSTemplateLiteral
        webView.evaluateJavaScript("window.FinalFinal.addCitationItems(JSON.parse(`\(escaped)`))") { _, _ in }
    }

    // Cloak ownership (mount-flash fix, doc-open-blank-regression follow-up) --
    // beginCloak(_:), endCloak(_:), cloakReason(from:), isZoomAcknowledgement(_:),
    // resolveCloakToken(from:), beginProjectResetCloak(), and handlePaintComplete(body:) --
    // lives in MilkdownCoordinator+CloakOwnership.swift, moved there to keep this file under
    // SwiftLint's file_length limit.

    /// Refresh all citations in the document
    /// Gets all citekeys from the editor, fetches their CSL data, and pushes it back
    @MainActor
    func refreshAllCitations() async {
        guard isEditorReady, let webView else {
            DebugLog.log(.zotero, "[MilkdownEditor] refreshAllCitations: editor not ready")
            return
        }

        DebugLog.log(.zotero, "[MilkdownEditor] Refreshing all citations...")

        // Get all citekeys from the document
        webView.evaluateJavaScript("JSON.stringify(window.FinalFinal.getAllCitekeys())") { [weak self] result, error in
            guard let self else { return }

            if let error {
                DebugLog.log(.zotero, "[MilkdownEditor] Failed to get citekeys: \(error.localizedDescription)")
                return
            }

            guard let jsonString = result as? String,
                  let data = jsonString.data(using: .utf8),
                  let citekeys = try? JSONDecoder().decode([String].self, from: data) else {
                DebugLog.log(.zotero, "[MilkdownEditor] Failed to decode citekeys")
                return
            }

            guard !citekeys.isEmpty else {
                DebugLog.log(.zotero, "[MilkdownEditor] No citations in document")
                return
            }

            DebugLog.log(.zotero, "[MilkdownEditor] Found \(citekeys.count) citekeys to refresh: \(citekeys)")

            // Fetch all citekeys from Zotero
            Task { @MainActor in
                await self.handleResolveCitekeys(citekeys)
            }
        }
    }

    // MARK: - Push-based content messaging

    /// Handle content pushed from JS via window.webkit.messageHandlers.contentChanged
    /// This is the view's content feed (word counts, section sync); the database is written from the page's block reports, not this push
    /// - Parameter wasUndo: P3 §4d -- forwarded to `onContentChange` so ContentView can
    ///   suppress re-correction for content that was just undone. KNOWN RESIDUAL: if any
    ///   guard below rejects this push (grace period, equality, corruption check), the
    ///   `wasUndo` signal carried by THIS specific message is dropped along with it --
    ///   mirrors CodeMirror's identical structure/residual, not a new gap introduced here.
    func handleContentPush(_ content: String, wasUndo: Bool = false) {
        // Slice 0 measurement (StructuralTrace.swift, `contentPush` span), only while tracing is on; `utf16.count`: `count` walks every Character.
        let traceSpan = StructuralTrace.span("contentPush", "chars=\(content.utf16.count)")
        defer { traceSpan.end() }
        guard !self.isCleanedUp, self.isEditorReady else { return }
        guard !self.isResettingContentBinding.wrappedValue else { self.notePushRefused(content); return }   // t-ba597502 (fix B)
        guard self.contentState == .idle else {
            DebugLog.log(.sync, "[SYNC-DIAG:ContentPush] REJECTED: contentState=\(self.contentState)")
            self.notePushRefused(content)
            return
        }

        let timeSincePush = Date().timeIntervalSince(self.lastPushTime)
        if timeSincePush < 0.2 && content != self.lastPushedContent { self.notePushRefused(content); return }   // 200 ms grace, recorded (G1)
        guard content != self.lastPushedContent else { return }

        // Corruption check (Milkdown-specific), first lines only (`Self.firstLine`): splitting a book (~640,000 chars) ran on every push.
        let pushedFirstLine = Self.firstLine(of: self.lastPushedContent)
        let receivedFirstLine = Self.firstLine(of: content)
        if pushedFirstLine.hasPrefix("#") && receivedFirstLine.hasPrefix("<br") { return }

        DebugLog.log(.sync, "[SYNC-DIAG:ContentPush] ACCEPTED: len(utf16)=\(content.utf16.count) firstH=" +
            "\(DebugLog.docText(Self.firstLine(of: content, startingWith: "#") ?? ""))")
        self.lastReceivedFromEditor = Date()
        self.lastPushedContent = content
        self.adoptingEditorContent = true   // a view update inside this write must push nothing (`adoptingEditorContent`'s doc)
        self.contentBinding.wrappedValue = content
        self.adoptingEditorContent = false
        self.onContentChange(content, wasUndo)
    }

    /// The text before the first newline (U+000A), as `components(separatedBy: "\n").first ?? ""` gave it, without splitting all of it ("\r" stays).
    static func firstLine(of text: String) -> String {
        let end = text.utf8.firstIndex(of: 0x0A) ?? text.endIndex
        return String(text.unicodeScalars[..<end])
    }

    /// The first line of `text` starting with `prefix`, or nil, as `components(separatedBy: "\n").first(where:)` gave it; builds only that line.
    static func firstLine(of text: String, startingWith prefix: String) -> String? {
        let bytes = text.utf8
        var lineStart = bytes.startIndex
        while lineStart < bytes.endIndex {
            let lineEnd = bytes[lineStart...].firstIndex(of: 0x0A) ?? bytes.endIndex
            if bytes[lineStart..<lineEnd].starts(with: prefix.utf8) {
                return String(text.unicodeScalars[lineStart..<lineEnd])
            }
            guard lineEnd < bytes.endIndex else { break }
            lineStart = bytes.index(after: lineEnd)
        }
        return nil
    }

    // MARK: - 3s Fallback Polling (stats + section title only)

    func startPolling() {
        pollingTimer?.invalidate()
        pollingTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollContent()
            }
        }
    }

    func pollContent() {
        guard !isCleanedUp, isEditorReady, let webView else { return }

        // Skip polling during content reset (project switch)
        guard !isResettingContentBinding.wrappedValue else {
            DebugLog.log(.sync, "[SYNC-DIAG:StatsTimer] SKIPPED: isResettingContent=true")
            return
        }

        // Skip polling during content transitions (zoom, hierarchy enforcement)
        guard contentState == .idle else {
            DebugLog.log(.sync, "[SYNC-DIAG:StatsTimer] SKIPPED: contentState=\(contentState)")
            return
        }

        let generationAtPoll = contentGeneration  // Capture BEFORE async call

        // Batched poll: stats + section title in a single JS call
        webView.evaluateJavaScript("window.FinalFinal.getPollData()") { [weak self] result, _ in
            guard let self, !self.isCleanedUp else { return }
            // Discard stale result if a state transition happened during the JS roundtrip
            guard self.contentGeneration == generationAtPoll else {
                DebugLog.log(.sync, "[MilkdownStatsTimer] Discarded stale result (gen \(generationAtPoll) != \(self.contentGeneration))")
                return
            }
            guard let jsonString = result as? String,
                  let data = jsonString.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            if let stats = json["stats"] as? [String: Any],
               let words = stats["words"] as? Int,
               let chars = stats["characters"] as? Int,
               words != self.lastPolledWordCount || chars != self.lastPolledCharacterCount {
                (self.lastPolledWordCount, self.lastPolledCharacterCount) = (words, chars)
                self.onStatsChange(words, chars)
            }
            let sectionTitle = (json["sectionTitle"] as? String) ?? ""
            let sectionBlockId = json["sectionBlockId"] as? String
            if sectionTitle != self.lastPolledSectionTitle || sectionBlockId != self.lastPolledSectionBlockId {
                (self.lastPolledSectionTitle, self.lastPolledSectionBlockId) = (sectionTitle, sectionBlockId)
                self.onSectionChange(sectionTitle)
                self.onSectionIdChange?(sectionBlockId, sectionTitle)
            }
        }
    }
}
