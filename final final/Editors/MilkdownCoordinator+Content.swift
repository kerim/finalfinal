//
//  MilkdownCoordinator+Content.swift
//  final final
//
//  Content management methods for MilkdownEditor.Coordinator.
//  Handles cleanup, content push/pull, cursor management, annotations, citations, and theming.
//

import SwiftUI
import WebKit

extension MilkdownEditor.Coordinator {

    func cleanup() {
        isCleanedUp = true
        // Stops notifyWebViewReadyWhenEditorReady's poll (MilkdownCoordinator+
        // MessageHandlers.swift) from calling onWebViewReady?(webView) into this now-dead
        // coordinator if a poll was still in flight when teardown happened.
        hasNotifiedWebViewReady = true
        spellcheckTask?.cancel()
        spellcheckTask = nil
        pollingTimer?.invalidate()
        pollingTimer = nil

        // Cancel every outstanding cloak fallback (mount-flash fix, doc-open-blank-regression
        // follow-up) -- cleanup() can run while this instance is still alive (unlike deinit),
        // so a fallback left armed here would fire later and call back into a coordinator
        // whose webView has already been torn down below.
        for (_, workItem) in cloakFallbackWorkItems {
            workItem.cancel()
        }
        cloakFallbackWorkItems.removeAll()
        outstandingCloaks.removeAll()

        clearObserver(&projectResetObserver)
        clearObserver(&toggleObserver)
        clearObserver(&insertBreakObserver)
        clearObserver(&annotationDisplayModesObserver)
        clearObserver(&insertAnnotationObserver)
        clearObserver(&toggleHighlightObserver)
        clearObserver(&citationLibraryObserver)
        clearObserver(&citationStyleObserver)
        clearObserver(&refreshAllCitationsObserver)
        clearObserver(&editorModeObserver)
        clearObserver(&spellcheckStateObserver)
        clearObserver(&smartQuotesStateObserver)
        clearObserver(&proofingModeObserver)
        clearObserver(&proofingSettingsObserver)
        clearObserver(&insertFootnoteObserver)
        clearObserver(&renumberFootnotesObserver)
        clearObserver(&scrollToFootnoteDefObserver)
        clearObserver(&footnoteDefsObserver)
        clearObserver(&blockSyncPushObserver)
        clearObserver(&zoomFootnoteStateObserver)
        clearObserver(&insertImageObserver)
        clearObserver(&insertTableObserver)
        clearObserver(&insertEquationObserver)
        clearObserver(&diagnosticsLoggingObserver)

        // Formatting command observers cleanup
        clearObserver(&toggleBoldObserver)
        clearObserver(&toggleItalicObserver)
        clearObserver(&toggleStrikethroughObserver)
        clearObserver(&setHeadingObserver)
        clearObserver(&toggleBulletListObserver)
        clearObserver(&toggleNumberListObserver)
        clearObserver(&toggleBlockquoteObserver)
        clearObserver(&toggleCodeBlockObserver)
        clearObserver(&toggleInlineCodeObserver)
        clearObserver(&insertLinkObserver)
        clearObserver(&insertCitationObserver)

        // Unregister all WKScriptMessageHandler channels registered in
        // registerMilkdownMessageHandlers(on:coordinator:) (MilkdownEditor.swift)
        // — without this, the WKUserContentController keeps a strong reference to this
        // Coordinator (via `controller.add(coordinator, name:)`) and it is never deallocated.
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        webView = nil
    }

    /// Remove `observer` from NotificationCenter (if still registered) and nil out the
    /// stored token. Used by `cleanup()`, which — unlike `deinit` — can run while the
    /// instance is still alive, so the tokens must be cleared to avoid double-removal.
    private func clearObserver(_ observer: inout NSObjectProtocol?) {
        if let unwrapped = observer {
            NotificationCenter.default.removeObserver(unwrapped)
        }
        observer = nil
    }

    /// Execute a formatting command via window.FinalFinal API
    func executeFormatting(_ method: String, argument: String? = nil) {
        guard isEditorReady, let webView else { return }
        let script: String
        if let arg = argument {
            script = "window.FinalFinal.\(method)(\(arg))"
        } else {
            script = "window.FinalFinal.\(method)()"
        }
        webView.evaluateJavaScript(script) { _, _ in }
    }

    func insertSectionBreak() {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.insertBreak()") { _, _ in }
    }

    /// Set editor appearance mode (WYSIWYG or source) - Phase C dual-appearance
    /// This toggles between rich text and markdown syntax view without swapping WebViews
    func setEditorAppearanceMode(_ mode: String) {
        guard isEditorReady, let webView else { return }
        let jsMode = mode.lowercased() == "source" ? "source" : "wysiwyg"
        webView.evaluateJavaScript("window.FinalFinal.setEditorMode('\(jsMode)')") { _, _ in }
    }

    /// Set annotation display modes in the editor
    /// - Parameters:
    ///   - modes: Per-type display modes (inline/collapsed)
    ///   - isPanelOnly: Global toggle to hide all annotations from editor
    ///   - hideCompletedTasks: Filter to hide completed task annotations
    func setAnnotationDisplayModes(
        _ modes: [AnnotationType: AnnotationDisplayMode],
        isPanelOnly: Bool = false,
        hideCompletedTasks: Bool = false
    ) {
        guard isEditorReady, let webView else { return }

        // Convert to JSON-friendly format
        var modeDict: [String: String] = [:]
        for (type, mode) in modes {
            modeDict[type.rawValue] = mode.rawValue
        }
        // Add special keys for global settings
        modeDict["__panelOnly"] = isPanelOnly ? "true" : "false"
        modeDict["__hideCompletedTasks"] = hideCompletedTasks ? "true" : "false"

        guard let jsonData = try? JSONSerialization.data(withJSONObject: modeDict),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return }

        let script = "window.FinalFinal.setAnnotationDisplayModes(\(jsonString))"
        webView.evaluateJavaScript(script) { _, _ in }
    }

    /// Insert an annotation at the current cursor position
    func insertAnnotation(type: AnnotationType) {
        guard isEditorReady, let webView else { return }
        let script = "window.FinalFinal.insertAnnotation('\(type.rawValue)')"
        webView.evaluateJavaScript(script) { _, _ in }
    }

    /// Toggle highlight mark on selected text (Cmd+Shift+H)
    func toggleHighlight() {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.toggleHighlight()") { _, _ in }
    }

    /// Push citation library to the editor for search and formatting
    func setCitationLibrary(_ itemsJSON: String) {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript(Self.setCitationLibraryScript(itemsJSON)) { _, _ in }
    }

    /// The JavaScript call that gives a Rich Text page its citation library. One builder for both callers: this coordinator's
    /// push into the live view (`setCitationLibrary` above) and `EditorPreloader.prefillCitations`' push into the standby page,
    /// so the standby page receives exactly the call the mount later makes.
    static func setCitationLibraryScript(_ itemsJSON: String) -> String {
        "window.FinalFinal.setCitationLibrary(JSON.parse(`\(itemsJSON.escapedForJSTemplateLiteral)`))"
    }

    /// Insert a footnote reference at the current cursor position.
    /// Captures the returned label via completion handler and posts notification
    /// for immediate Notes section creation (bypasses 3s debounce).
    func insertFootnoteAtCursor() {
        guard isEditorReady, let webView else { return }
        // JS insertFootnote() sends postMessage({label}) which triggers .footnoteInsertedImmediate
        // via the footnoteInserted message handler — no need to post from completion handler
        webView.evaluateJavaScript("window.FinalFinal.insertFootnote()") { _, error in
            if let error {
                DebugLog.log(.editor, "[FootnoteSyncService] insertFootnote evaluateJavaScript error: \(DebugLog.jsErrorSummary(error))")
            }
        }
    }

    /// Scroll to the footnote definition [^N]: in the Notes section.
    ///
    /// E1: `blockId`, when non-nil, routes through the new `focusFootnoteDefinition(label,
    /// blockId)` JS API -- resolves the definition's real DB block id via
    /// `getAllBlockIds()` first, before falling back to the pre-existing node-by-label and
    /// text-search paths (see `footnote-plugin.ts`'s own doc comment for the full fallback
    /// chain). `blockId == nil` (the label-only pre-Stage-E call shape, e.g. click-to-navigate
    /// from a footnote_ref NodeView, or a caller with no DB id in hand) preserves the exact
    /// prior behavior by calling the original `scrollToFootnoteDefinition(label)` JS API
    /// directly.
    func scrollToFootnoteDefinition(label: String, blockId: String? = nil) {
        guard isEditorReady, let webView else { return }
        guard label.allSatisfy(\.isNumber) else { return }
        // This call is about to place the cursor in the footnote definition itself -- that
        // placement must win outright over any stale mode-switch cursor-restore still in
        // flight (see restoreCursorPositionIfNeeded()'s doc comment for the race this closes).
        // Cancel a pending delayed restore, clear the idempotence guard so a *future* restore
        // isn't wrongly treated as already-consumed, and drop whatever position is currently
        // sitting in the binding so it can't fire again after this placement lands.
        cursorRestoreWorkItem?.cancel()
        cursorRestoreWorkItem = nil
        consumedCursorRestore = nil
        DispatchQueue.main.async { [weak self] in
            self?.cursorPositionToRestoreBinding.wrappedValue = nil
        }
        let script: String
        if let blockId, !blockId.isEmpty {
            let escapedBlockId = blockId.escapedForJSTemplateLiteral
            script = "window.FinalFinal.focusFootnoteDefinition('\(label)', `\(escapedBlockId)`)"
        } else {
            script = "window.FinalFinal.scrollToFootnoteDefinition('\(label)')"
        }
        webView.evaluateJavaScript(script) { [weak webView] _, _ in
            // Ensure WKWebView is macOS first responder for caret rendering
            // (JS view.focus() sets DOM focus but not the NSWindow responder chain)
            if let webView, let window = webView.window {
                window.makeFirstResponder(webView)
            }
        }
    }

    /// Renumber footnote references in the editor using old→new label mapping
    func renumberFootnotes(mapping: [String: String]) {
        guard isEditorReady, let webView else { return }
        guard let jsonData = try? JSONSerialization.data(withJSONObject: mapping),
              let json = String(data: jsonData, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.FinalFinal.renumberFootnotes(\(json))") { _, _ in }
    }

    func setZoomFootnoteState(zoomed: Bool, maxLabel: Int) {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript(
            "window.FinalFinal.setZoomFootnoteState(\(zoomed), \(maxLabel))"
        ) { _, _ in }
    }

    func setFootnoteDefinitions(_ defs: [String: String]) {
        guard isEditorReady, let webView else { return }
        // Convert to JSON and call the API
        guard let jsonData = try? JSONSerialization.data(withJSONObject: defs),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return }
        let escaped = jsonString.escapedForJSTemplateLiteral
        webView.evaluateJavaScript("window.FinalFinal.setFootnoteDefinitions(JSON.parse(`\(escaped)`))") { _, _ in }
    }

    /// Set CSL style for citation formatting
    func setCitationStyle(_ styleXML: String) {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript(Self.setCitationStyleScript(styleXML)) { _, _ in }
    }

    /// The JavaScript call that gives a Rich Text page its CSL style. One builder for both callers: this
    /// coordinator's push into the live view (`setCitationStyle` above) and `EditorPreloader`'s push into the
    /// standby page, so the two can never escape the style differently.
    ///
    /// A hand-rolled backtick-only replace here used to let a `${...}` sequence inside the
    /// style XML (or a stray backslash) break out of the JS template literal -- every
    /// other bridge call in this file uses the shared escapedForJSTemplateLiteral helper
    /// (see setCitationLibrary, setFootnoteDefinitions above) for exactly this reason.
    static func setCitationStyleScript(_ styleXML: String) -> String {
        "window.FinalFinal.setCitationStyle(`\(styleXML.escapedForJSTemplateLiteral)`)"
    }

    /// Get all citekeys used in the document (for bibliography generation)
    func getBibliographyCitekeys(completion: @escaping ([String]) -> Void) {
        guard isEditorReady, let webView else {
            completion([])
            return
        }
        webView.evaluateJavaScript("JSON.stringify(window.FinalFinal.getBibliographyCitekeys())") { result, _ in
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let keys = try? JSONDecoder().decode([String].self, from: data) else {
                completion([])
                return
            }
            completion(keys)
        }
    }

    func saveCursorPositionBeforeCleanup() {
        guard isEditorReady, let webView, !isCleanedUp else { return }
        webView.evaluateJavaScript("JSON.stringify(window.FinalFinal.getCursorPosition())") { [weak self] result, _ in
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let line = dict["line"] as? Int,
                  let column = dict["column"] as? Int else { return }
            let scrollFraction = dict["scrollFraction"] as? Double ?? 0
            let cursorIsVisible = dict["cursorIsVisible"] as? Bool ?? true
            let topLine = dict["topLine"] as? Double ?? 1.0
            self?.onCursorPositionSaved(CursorPosition(
                line: line,
                column: column,
                scrollFraction: scrollFraction,
                cursorIsVisible: cursorIsVisible,
                topLine: topLine
            ))
        }
    }

    /// Save cursor and post notification for two-phase toggle
    /// IMPORTANT: Also syncs content to binding BEFORE cursor save to prevent content loss
    func saveAndNotify() {
        // A genuinely new save-cursor cycle starts here -- clear the consumed-position guard
        // so an identical position saved a second time (e.g. after another mode switch) is
        // still eligible to be restored by restoreCursorPositionIfNeeded(), rather than being
        // silently treated as an already-applied replay of the earlier one.
        consumedCursorRestore = nil

        guard isEditorReady, let webView, !isCleanedUp else {
            // Editor not ready - post notification with start position
            NotificationCenter.default.post(
                name: .didSaveCursorPosition,
                object: nil,
                userInfo: ["position": CursorPosition.start]
            )
            return
        }

        // RACE CONDITION FIX: If we have a pending cursor restore that hasn't completed,
        // use that position instead of reading from the editor (which would return wrong value)
        if let pending = pendingCursorRestore {
            NotificationCenter.default.post(
                name: .didSaveCursorPosition,
                object: nil,
                userInfo: ["position": pending]
            )
            return
        }

        // Skip content capture while a switch to Rich Text is still handing the new editor its content (.editorTransition ends in
        // onWebViewReady, right after setContentWithBlockIds returns): until then this editor's document is not yet the project's,
        // so reading it back would save the wrong text. (An older version of this comment blamed Milkdown returning "missing # from
        // headers"; it was written 2026-03-15, before 2026-06-09, with no reproduction on file, and the heading-survival VM test finds
        // headings intact.)
        // Still save cursor and fire the toggle notification so the toggle proceeds.
        if contentState == .editorTransition {
            DebugLog.log(.editor, "[CURSOR-SYNC] MW.saveAndNotify: SKIPPING content capture (editorTransition)")
            saveCursorAndNotify()
            return
        }

        // CONTENT SYNC: Fetch and save content BEFORE cursor to prevent content loss during toggle
        webView.evaluateJavaScript("window.FinalFinal.getContent()") { [weak self] contentResult, _ in
            guard let self, !self.isCleanedUp else {
                self?.saveCursorAndNotify()
                return
            }

            if let reply = contentResult as? String {
                let content = reply.contiguousUTF8Copy  // native text once, where it arrives (see `BlockSyncService.fetchContentFromWebView`)
                DebugLog.log(.editor, "[SAVE+NOTIFY] getContent returned length=\(content.count)")
                self.lastPushedContent = content
                self.contentBinding.wrappedValue = content
            }

            // Now save cursor position
            self.saveCursorAndNotify()
        }
    }

    /// Internal: save cursor position and post notification
    func saveCursorAndNotify() {
        guard let webView, !isCleanedUp else {
            NotificationCenter.default.post(
                name: .didSaveCursorPosition,
                object: nil,
                userInfo: ["position": CursorPosition.start]
            )
            return
        }

        webView.evaluateJavaScript("JSON.stringify(window.FinalFinal.getCursorPosition())") { result, _ in
            var position = CursorPosition.start
            if let json = result as? String,
               let data = json.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let line = dict["line"] as? Int,
               let column = dict["column"] as? Int {
                let scrollFraction = dict["scrollFraction"] as? Double ?? 0
                let cursorIsVisible = dict["cursorIsVisible"] as? Bool ?? true
                let topLine = dict["topLine"] as? Double ?? 1.0
                position = CursorPosition(
                    line: line,
                    column: column,
                    scrollFraction: scrollFraction,
                    cursorIsVisible: cursorIsVisible,
                    topLine: topLine
                )
            }

            DebugLog.log(.editor,
                "[CURSOR-SYNC] MW.saveCursor: line=\(position.line) col=\(position.column) visible=\(position.cursorIsVisible)")

            NotificationCenter.default.post(
                name: .didSaveCursorPosition,
                object: nil,
                userInfo: ["position": position]
            )
        }
    }

    /// t-ba597502 (fix B): `handleContentPush` refused the page report `content` (a rebuild or transition is running). When it differs from the
    /// text Swift holds the page has edited something Swift has not seen (an echo of `lastPushedContent` tells nothing); the footnote check of
    /// the merged text the rebuild then assigns to `content` must run, because that text carries the page's live blocks.
    func notePushRefused(_ content: String) {
        if content != lastPushedContent { onContentPushDropped?() }
    }

    func shouldPushContent(_ newContent: String) -> Bool {
        // A view update inside `handleContentPush`'s binding write sees the old `content` against the new `lastPushedContent`: the
        // editor already holds the new text, so neither may be pushed (b3-notes.md, second regression). Lengths only in the log.
        if adoptingEditorContent {
            DebugLog.log(.sync, "[SYNC-DIAG:UpdateNSView] HELD during editor-content adoption len=\(newContent.utf16.count) "
                + "adopting=\(lastPushedContent.utf16.count)")
            return false
        }
        let timeSinceLastReceive = Date().timeIntervalSince(lastReceivedFromEditor)
        if timeSinceLastReceive < 0.6 && newContent == lastPushedContent {
            return false
        }
        return newContent != lastPushedContent
    }

    func setContent(_ markdown: String) {
        guard isEditorReady, let webView else { return }

        lastPushedContent = markdown
        lastPushTime = Date()  // Record push time: the page's own push right after this one is dropped (grace period in `handleContentPush`)

        // Use JSONEncoder to properly encode string with all special characters escaped
        // JSONEncoder handles strings directly (unlike JSONSerialization which needs Array/Dict)
        guard let jsonData = try? JSONEncoder().encode(markdown),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            DebugLog.log(.editor, "[MilkdownEditor] setContent: Failed to encode markdown as JSON")
            return
        }

        // Use the direct isZoomingContent flag instead of contentState check.
        // isZoomingContent is set in the same updateNSView cycle as the content change,
        // so it's guaranteed to be fresh (unlike contentState which may be stale due to
        // SwiftUI's reactive notification timing).
        let shouldScrollToStart = isZoomingContent

        // Hide WKWebView at compositor level during zoom transitions
        // This prevents visible scroll animation by hiding at the CALayer level
        // before any content changes, ensuring no intermediate frames are visible.
        // Mount-flash fix (doc-open-blank-regression follow-up): migrated onto the
        // token-based cloak system (beginCloak/endCloak, MilkdownCoordinator+
        // MessageHandlers.swift) so a project reset landing mid-zoom can't have its own
        // release prematurely reveal a WebView zoom is still relying on staying hidden.
        //
        // paintcomplete-zoom-reason: the minted token is threaded through to the JS call as
        // `cloakToken` below, and echoed back verbatim in that call's `paintComplete` post
        // (`reason: 'zoom', token: <this>`, web/milkdown/src/api-content.ts's `setContent`) --
        // the same explicit-token pattern `beginProjectResetCloak()` already uses. This closes
        // the reason-only ambiguity a prior version of this comment warned about: minting a
        // `.zoom` token here used to risk having ITS release consumed by an unrelated,
        // reason-less block-sync paint (`BlockSyncService.setContentWithBlockIds`'s 9 call
        // sites, none of which carry a `reason` or `token` and so can never resolve to this
        // token now that resolution requires one or the other -- see `resolveCloakToken`).
        var optionParts: [String] = []
        // Hoisted out of the `if shouldScrollToStart` block below (must-fix #3, review round
        // 3) so it's still in scope in the evaluateJavaScript completion handler further
        // down -- needed there to release this exact cloak if the JS call itself throws.
        var zoomCloakToken: Int?
        if shouldScrollToStart {
            let token = beginCloak(.zoom)
            zoomCloakToken = token
            optionParts.append("scrollToStart: true")
            optionParts.append("cloakToken: \(token)")
        }
        let optionsArg = optionParts.isEmpty ? "" : ", {\(optionParts.joined(separator: ", "))}"

        // Set content and then read it back to confirm (acknowledgement pattern)
        // This ensures WebView has processed the content before we continue
        webView.evaluateJavaScript("""
            window.FinalFinal.setContent(\(jsonString)\(optionsArg));
            window.FinalFinal.getContent();
        """) { [weak self] _, error in
            // If the evaluateJavaScript call itself threw -- e.g. window.FinalFinal is gone
            // because a project reset landed mid-zoom -- no `paintComplete` will ever arrive
            // to release this cloak, and it would otherwise sit out the full ~2.5s fallback
            // with the editor invisible the whole time (must-fix #3, review round 3).
            if shouldScrollToStart, error != nil, let zoomCloakToken {
                self?.endCloak(zoomCloakToken)
            }
            // For zoom transitions, DON'T show WebView here - wait for paintComplete message
            // The JS double-RAF pattern will signal when paint is complete
            if !shouldScrollToStart {
                // For non-zoom content changes, call acknowledgement immediately
                if let callback = self?.onContentAcknowledged {
                    self?.onContentAcknowledged = nil  // One-shot callback
                    callback()
                }
            }
            // For zoom transitions, the paintComplete handler will show the WebView
            // and call the acknowledgement callback
        }
    }

    func setFocusMode(_ enabled: Bool) {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.setFocusMode(\(enabled))") { _, _ in }
    }

    /// Typewriter scrolling config. Modelled on `setFocusMode` above: one
    /// `evaluateJavaScript` call, idempotent on the JS side.
    /// Returns whether the config actually reached JS. The not-ready guard rejects the
    /// send on the preload-not-ready branch, and a rejected send must NOT be recorded as
    /// delivered or the config is dropped for the session.
    @discardableResult
    func setTypewriterConfig(enabled: Bool, lineOffset: Int) -> Bool {
        guard isEditorReady, let webView else { return false }
        webView.evaluateJavaScript(
            "window.FinalFinal.setTypewriterConfig({enabled: \(enabled), lineOffset: \(lineOffset)})"
        ) { _, error in
            if let error {
                DebugLog.log(.editor, "[MilkdownEditor] setTypewriterConfig JS error: \(DebugLog.jsErrorSummary(error))")
            }
        }
        return true
    }

    /// Sends the desired config if the last DELIVERED one differs. Called below the
    /// project-reset guard in `updateNSView`, and again from `applyPersistedToggleStates()`
    /// (the existing ready-flip hook), so a config whose first send the not-ready guard
    /// rejected is retried the moment the editor becomes ready.
    func pushTypewriterConfigIfNeeded() {
        let desired = desiredTypewriterConfig
        guard lastTypewriterSent != desired else { return }
        DebugLog.log(
            .editor,
            "[MilkdownEditor] setTypewriterConfig enabled=\(desired.enabled) lineOffset=\(desired.lineOffset)"
        )
        if setTypewriterConfig(enabled: desired.enabled, lineOffset: desired.lineOffset) {
            lastTypewriterSent = desired
        }
    }

    func setSpellcheck(_ enabled: Bool) {
        guard isEditorReady, let webView else { return }
        let jsFunctionName = enabled ? "enableSpellcheck" : "disableSpellcheck"
        webView.evaluateJavaScript("window.FinalFinal.\(jsFunctionName)()") { _, _ in }
    }

    func triggerSpellcheck() {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.triggerSpellcheck()") { _, _ in }
    }

    func setSmartQuotes(_ enabled: Bool) {
        guard isEditorReady, let webView else { return }
        let jsFunctionName = enabled ? "enableSmartQuotes" : "disableSmartQuotes"
        webView.evaluateJavaScript("window.FinalFinal.\(jsFunctionName)()") { _, _ in }
    }

    /// Applies the persisted spellcheck/smart-quotes toggle state to this editor instance.
    /// Each fresh WKWebView (new load, or a preloaded instance just claimed from
    /// EditorPreloader) starts its JS module state at the default (enabled), independent
    /// of whatever the Edit menu currently shows. The one-shot app-launch notification only
    /// reaches whichever coordinator happens to exist at that moment — every editor created
    /// later (e.g. every WYSIWYG/Source mode switch creates a fresh Coordinator+WKWebView)
    /// never received it. Call this whenever isEditorReady flips true, not just on launch.
    func applyPersistedToggleStates() {
        let spellingOn = UserDefaults.standard.bool(forKey: "isSpellingEnabled", defaultingTo: true)
        let grammarOn = UserDefaults.standard.bool(forKey: "isGrammarEnabled", defaultingTo: true)
        setSpellcheck(spellingOn || grammarOn)
        setSmartQuotes(UserDefaults.standard.bool(forKey: "isSmartQuotesEnabled", defaultingTo: true))
        // Retry a typewriter config whose earlier send the not-ready guard rejected. This is
        // the ready-flip hook, so a persisted enabled state that arrived before readiness is
        // delivered here rather than being lost for the session.
        pushTypewriterConfigIfNeeded()
        // Slice 0 measurement (StructuralTrace.swift): switch the editor's typing trace on when tracing is on. `nil` while it
        // is off, so nothing is sent and the editor posts no trace messages.
        if let script = StructuralTrace.editorLoadTraceFlagScript, isEditorReady, let webView {
            webView.evaluateJavaScript(script) { _, _ in }
        }
    }

    /// Slice 0 measurement (StructuralTrace.swift): the Diagnostics toggle changed with this editor already loaded, so tell the
    /// editor to start (or stop) its typing trace. Sends the current state, on or off.
    func pushTraceTypingFlag() {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript(StructuralTrace.editorTraceFlagScript(on: StructuralTrace.isOn)) { _, _ in }
    }

    func setTheme(_ cssVariables: String) {
        guard isEditorReady, let webView else { return }
        let escaped = cssVariables.escapedForJSTemplateLiteral
        webView.evaluateJavaScript("window.FinalFinal.setTheme(`\(escaped)`)") { _, _ in }
    }

    func scrollToOffset(_ offset: Int) {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.scrollToOffset(\(offset))") { _, _ in }
    }

    /// Scroll to the nth annotation in the ProseMirror document (ordinal index matching)
    func scrollToAnnotation(index: Int) {
        guard isEditorReady, let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.scrollToAnnotation(\(index))") { _, _ in }
    }

    /// Scroll to a block by its ID (uses ProseMirror position lookup, avoids character offset issues with atom nodes)
    func scrollToBlock(_ blockId: String) {
        guard isEditorReady, let webView else { return }
        let escaped = blockId.escapedForJSTemplateLiteral
        webView.evaluateJavaScript("window.FinalFinal.scrollToBlock(`\(escaped)`)") { _, _ in }
    }

    func getCursorPosition(completion: @escaping (CursorPosition) -> Void) {
        guard isEditorReady, let webView else {
            completion(.start)
            return
        }
        webView.evaluateJavaScript("JSON.stringify(window.FinalFinal.getCursorPosition())") { result, _ in
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let line = dict["line"] as? Int,
                  let column = dict["column"] as? Int else {
                completion(.start)
                return
            }
            let scrollFraction = dict["scrollFraction"] as? Double ?? 0
            let cursorIsVisible = dict["cursorIsVisible"] as? Bool ?? true
            let topLine = dict["topLine"] as? Double ?? 1.0
            completion(CursorPosition(line: line, column: column, scrollFraction: scrollFraction, cursorIsVisible: cursorIsVisible, topLine: topLine))
        }
    }

    func setCursorPosition(_ position: CursorPosition, completion: (() -> Void)? = nil) {
        guard isEditorReady, let webView else {
            completion?()
            return
        }

        // Track pending cursor restore to handle race conditions with toggle
        pendingCursorRestore = position

        webView.evaluateJavaScript(
            "window.FinalFinal.setCursorPosition({line: \(position.line), column: \(position.column)})"
        ) { [weak self] _, _ in
            // Clear pending restore now that JS has executed
            self?.pendingCursorRestore = nil
            completion?()
        }
    }
}
