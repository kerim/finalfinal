//
//  MilkdownCoordinator+MessageDispatch.swift
//  final final
//
//  WKScriptMessageHandler entry point for MilkdownEditor.Coordinator, split out
//  of MilkdownCoordinator+MessageHandlers.swift to keep that file under SwiftLint's
//  file_length limit and to keep userContentController's cyclomatic complexity
//  low. A flat `switch message.name` over all 17 message names scores far too
//  high because SwiftLint's cyclomatic_complexity rule counts conditionals inside
//  nested closures (the `Task { @MainActor in }` hop for every branch) — so
//  dispatch is split into two tiers: the delegate method fans out to one router
//  per message family, and each router's own switch/guard bodies stay small.
//

import SwiftUI
import WebKit

extension MilkdownEditor.Coordinator {

    // MARK: - Tier 1: WKScriptMessageHandler entry point

    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if handleContentMessage(message) { return }
        if handleDiagnosticMessage(message) { return }
        if handleCitationMessage(message) { return }
        if handleNavigationMessage(message) { return }
        if handleMediaMessage(message) { return }
        if handleFootnoteMessage(message) { return }
        if handleUndoMessage(message) { return }
        // `handleEscapeLadderMessage` is @MainActor (matching `routeStructuralRequest`'s
        // isolation, and the actual runtime guarantee that WebKit delivers script messages on
        // the main thread) -- `assumeIsolated` bridges the call from this nonisolated delegate
        // method without a `Task` hop, preserving the synchronous return value the dispatch
        // chain above relies on.
        if MainActor.assumeIsolated({ handleEscapeLadderMessage(message) }) { return }
        _ = handleSpellcheckMessage(message)
    }

    /// Unified-undo bridge messages (docs/architecture/unified-undo.md's registry/descriptor
    /// bridge protocol section) -- Phase 3.
    nonisolated func handleUndoMessage(_ message: WKScriptMessage) -> Bool {
        switch message.name {
        case "structuralUndoRequested":
            guard let body = message.body as? [String: Any], let opId = body["opId"] as? String else { return true }
            // `held`: the editor sent this request out of its own press queue (fix round 5, "allowance"); absent means a press sent
            // straight from the key.
            let held = (body["held"] as? Bool) ?? false
            let requestingWebView = message.webView
            Task { @MainActor in
                await routeStructuralRequest(
                    opId: opId, direction: .undo, held: held, from: requestingWebView, editorLabel: "MilkdownEditor")
            }
            return true

        case "structuralRedoRequested":
            guard let body = message.body as? [String: Any], let opId = body["opId"] as? String else { return true }
            let held = (body["held"] as? Bool) ?? false
            let requestingWebView = message.webView
            Task { @MainActor in
                await routeStructuralRequest(
                    opId: opId, direction: .redo, held: held, from: requestingWebView, editorLabel: "MilkdownEditor")
            }
            return true

        case "undoHeldPressSettled":
            // A press the editor held ended without a request to Swift (a plain text undo took it, or it was dropped): the lifecycle's
            // wait for presses made before the barrier stops counting it (`StructuralCommandGate.settleHeldPresses`).
            guard let body = message.body as? [String: Any], let count = body["count"] as? Int else { return true }
            let requestingWebView = message.webView
            Task { @MainActor in
                routeUndoHeldPressSettled(count: count, from: requestingWebView, editorLabel: "MilkdownEditor")
            }
            return true

        case "historyEdited":
            // Redo-branch barrier (plan §4.6): a genuine text edit landed while a structural
            // redo entry exists. Doc-equality routing (§4.2) alone is NOT self-correcting here
            // -- a later text undo/redo can land the live doc back at byte-equality with a now-
            // stale redo entry's preOpDoc, letting an abandoned structural redo fire again. Tell
            // the controller to invalidate the redo branch, mirroring the sibling
            // structuralUndoRequested/structuralRedoRequested cases' webview-identity-guarded
            // routing above.
            DebugLog.log(.undo, "[MilkdownEditor] historyEdited: real edit while structural redo entry exists")
            let requestingWebView = message.webView
            Task { @MainActor in
                await routeHistoryEdited(from: requestingWebView, editorLabel: "MilkdownEditor")
            }
            return true

        case "structuralUndoRefused":
            // Refusal UX (plan §4.2): neither a structural entry nor text history was
            // available for this Cmd-Z/Cmd-Shift-Z.
            guard let body = message.body as? [String: Any] else { return true }
            let direction = (body["direction"] as? String) ?? "undo"
            DebugLog.log(.undo, "[MilkdownEditor] structural undo refused (direction=\(direction)): beeping")
            Task { @MainActor in
                NSSound.beep()
            }
            return true

        default:
            return false
        }
    }

    // MARK: - Tier 2: family routers

    /// Hot-path content sync messages: section/content/selection push from JS.
    nonisolated func handleContentMessage(_ message: WKScriptMessage) -> Bool {
        switch message.name {
        case "sectionChanged":
            guard let data = message.body as? [String: Any] else { return true }
            let title = (data["title"] as? String) ?? ""
            let blockId = data["blockId"] as? String
            Task { @MainActor in
                self.applySectionChange(title: title, blockId: blockId)
            }
            return true

        case "contentChanged":
            // P3 (4c, undo-mode-switch-focus second timing gap): main.ts now posts an object
            // `{content, wasUndo}` instead of a bare string. Bare-string fallback is
            // UNSAFE-SILENT (means the web bundle wasn't rebuilt -- wasUndo silently reads as
            // false), so it's logged once per occurrence rather than swallowed.
            let content: String?
            let wasUndo: Bool
            if let body = message.body as? [String: Any] {
                content = body["content"] as? String
                wasUndo = (body["wasUndo"] as? Bool) ?? false
            } else if let bareString = message.body as? String {
                content = bareString
                wasUndo = false
                DebugLog.log(.sync, "[MilkdownEditor] contentChanged arrived as a bare string -- stale web bundle? run: cd web && pnpm build")
            } else {
                content = nil
                wasUndo = false
            }
            guard let content else { return true }
            Task { @MainActor in
                self.lastContentChangeWasUndo = wasUndo
                // P3 (4d): forwarded through to onContentChange, which ContentView wires
                // to construct/invalidate editorState.reconcileSuppression (the M1 token
                // design) -- see MilkdownEditor's onContentChange doc comment.
                self.handleContentPush(content, wasUndo: wasUndo)
            }
            return true

        case "blockReport":
            // Phase 5 job B3: a block report, the writer's input. Taken in synchronously, here in the delegate callback with no `Task`
            // hop (b2-b4-design.md correction 5), so its writer turn is reserved in delivery order, before any later page reply is handled.
            let body = message.body
            let page = message.webView
            MainActor.assumeIsolated { ReportApplier.route(body: body, from: page) }
            return true

        case "selectionChanged":
            guard let text = message.body as? String else { return true }
            Task { @MainActor in
                self.onSelectionChange?(text)
            }
            return true

        default:
            return false
        }
    }

    nonisolated func handleDiagnosticMessage(_ message: WKScriptMessage) -> Bool {
        // Slice 0 measurement (StructuralTrace.swift): the editor posts these two only while Swift has switched its typing
        // trace on (`setTraceTyping`), and Swift stamps them on arrival. Handled inline, with no Task hop, so the echo time
        // is as close to the frame as the message queue allows.
        switch message.name {
        case "typingEcho":
            StructuralTrace.noteEcho(edits: (message.body as? [String: Any])?["n"] as? Int)
            return true
        case "typingTrace":
            if let body = message.body as? [String: Any] { StructuralTrace.noteTypingTraceMessage(body) }
            return true
        case "efRemovalPainted":
            // Slice 0 trace of the editor-first delete: the first frame after the removal was dispatched. Silent unless tracing is on.
            StructuralTrace.log("removal painted")
            return true
        case "undoQueueDropped":
            // Addendum A4: the JS undo coordinator's 30 s safety net gave up on queued presses. One warning toast, routed to
            // the controller of the window that posted it (same identity guard as `historyEdited`).
            let requestingWebView = message.webView
            Task { @MainActor in
                routeUndoQueueDropped(from: requestingWebView, editorLabel: "MilkdownEditor")
            }
            return true
        default:
            break
        }
        guard message.name == "errorHandler" else { return false }
        guard let body = message.body as? [String: Any] else { return true }
        // errorHandler runs synchronously today — do not wrap this in a Task.
        logJSDiagnostic(body: body)
        return true
    }

    nonisolated func handleCitationMessage(_ message: WKScriptMessage) -> Bool {
        switch message.name {
        case "openCitationPicker":
            guard let requestId = message.body as? Int else { return true }
            Task { @MainActor in
                await self.handleOpenCitationPicker(requestId: requestId)
            }
            return true

        case "resolveCitekeys":
            guard let citekeys = message.body as? [String] else { return true }
            Task { @MainActor in
                await self.handleResolveCitekeys(citekeys)
            }
            return true

        default:
            return false
        }
    }

    nonisolated func handleNavigationMessage(_ message: WKScriptMessage) -> Bool {
        switch message.name {
        case "paintComplete":
            // Mount-flash fix (doc-open-blank-regression follow-up): the body now carries an
            // optional `reason`/`token` pair the cloak-ownership system uses to resolve which
            // outstanding cloak this release is for -- see handlePaintComplete's doc comment
            // (MilkdownCoordinator+MessageHandlers.swift).
            let body = message.body as? [String: Any]
            Task { @MainActor in
                self.handlePaintComplete(body: body)
            }
            return true

        case "openURL":
            guard let urlString = message.body as? String else { return true }
            Task { @MainActor in
                self.openExternalURL(urlString)
            }
            return true

        case "zoomHeadingClicked":
            // Always-on editor interaction (no Focus Mode gate) -- heading-zoom-click-handler.ts
            // sent this from a Cmd-click on a heading. The real gating (contentState == .idle,
            // temp-id, zoom-toggle, unknown-section) lives in HeadingZoomClickRouter.decide,
            // invoked from ContentView.handleZoomHeadingClicked on the .zoomHeadingClicked
            // notification posted below -- this dispatch case only forwards the blockId.
            //
            // Posted with `object: message.webView` (not nil) so a multi-window ContentView's
            // `.onReceive` can filter to its own webview -- mirrors the webview-identity-guarded
            // routing on the structuralUndoRequested/structuralRedoRequested/historyEdited cases
            // above, which exists for the same reason: NotificationCenter.default is a single
            // shared bus, so an un-scoped post would let a Cmd-click in a background window's
            // editor zoom the FOREGROUND window's document instead.
            DebugLog.log(.editor, "[ZoomClick] zoomHeadingClicked message received, body: \(message.body)")
            guard let body = message.body as? [String: Any], let blockId = body["blockId"] as? String else {
                DebugLog.log(.editor, "[MilkdownEditor] zoomHeadingClicked message missing blockId — ignoring")
                return true
            }
            let requestingWebView = message.webView
            Task { @MainActor in
                NotificationCenter.default.post(
                    name: .zoomHeadingClicked, object: requestingWebView, userInfo: ["blockId": blockId])
            }
            return true

        default:
            return false
        }
    }

    nonisolated func handleMediaMessage(_ message: WKScriptMessage) -> Bool {
        switch message.name {
        case "pasteImage":
            guard let body = message.body as? [String: Any] else { return true }
            Task { @MainActor in
                self.handlePasteImage(body)
            }
            return true

        case "requestImagePicker":
            Task { @MainActor in
                self.handleImagePicker()
            }
            return true

        case "updateImageMeta":
            guard let body = message.body as? [String: Any] else { return true }
            Task { @MainActor in
                self.handleUpdateImageMeta(body)
            }
            return true

        case "tableInsertTruncated":
            guard let body = message.body as? [String: Any] else { return true }
            Task { @MainActor in
                let rows = body["rows"] as? Int ?? 0
                let cols = body["cols"] as? Int ?? 0
                self.presentTableTruncatedNotice(rows: rows, cols: cols)
            }
            return true

        case "openEquationDialog":
            Task { @MainActor in
                EquationDialog.present(for: self.webView, logLabel: "MilkdownEditor")
            }
            return true

        default:
            return false
        }
    }

    nonisolated func handleFootnoteMessage(_ message: WKScriptMessage) -> Bool {
        switch message.name {
        case "footnoteInserted":
            // Sync editor content BEFORE posting notification to prevent stale DB body overwrite
            guard let body = message.body as? [String: Any],
                  let label = body["label"] as? String, !label.isEmpty else { return true }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncContentAfterFootnoteInsert(label: label)
            }
            return true

        case "navigateToFootnote":
            guard let body = message.body as? [String: Any] else { return true }
            Task { @MainActor in
                guard let label = body["label"] as? String,
                      let direction = body["direction"] as? String else { return }
                self.handleNavigateToFootnote(label: label, direction: direction)
            }
            return true

        default:
            return false
        }
    }

    /// Routing MUST stay inside the main-actor Task: the `guard let body … let action` AND
    /// the whole `switch action` run inside `Task { @MainActor in }`, which is what puts
    /// `SpellCheckService.shared.learnWord`/`.ignoreWord` and `ProofingSettings.shared.disableRule`
    /// on the main actor. Do not hoist the cast or the switch into this `nonisolated` router.
    nonisolated func handleSpellcheckMessage(_ message: WKScriptMessage) -> Bool {
        guard message.name == "spellcheck" else { return false }
        Task { @MainActor in
            guard let body = message.body as? [String: Any],
                  let action = body["action"] as? String else { return }

            switch action {
            case "check":
                self.performSpellcheckCheck(body: body)

            case "learn":
                guard let word = body["word"] as? String else { return }
                SpellCheckService.shared.learnWord(word)

            case "ignore":
                guard let word = body["word"] as? String else { return }
                SpellCheckService.shared.ignoreWord(word)

            case "disableRule":
                guard let ruleId = body["ruleId"] as? String else { return }
                ProofingSettings.shared.disableRule(ruleId)
                NotificationCenter.default.post(name: .proofingSettingsChanged, object: nil)

            default: break
            }
        }
        return true
    }

    // MARK: - Extracted message bodies

    /// Applies a push-based section change from JS (instant sidebar highlight).
    @MainActor
    func applySectionChange(title: String, blockId: String?) {
        guard self.contentState == .idle else { return }
        guard !self.isResettingContentBinding.wrappedValue else { return }
        self.onSectionChange(title)
        self.onSectionIdChange?(blockId, title)
    }

    /// Logs a diagnostic/error message forwarded from the JS `window.onerror` /
    /// `unhandledrejection` handlers or explicit debug postMessage calls.
    nonisolated func logJSDiagnostic(body: [String: Any]) {
        let msgType = body["type"] as? String ?? "unknown"
        let msg = body["message"] as? String ?? "unknown"
        let prefix = "[MilkdownEditor]"

        switch msgType {
        case "sync-diag":
            DebugLog.log(.sync, "\(prefix) JS SYNC-DIAG: \(msg)")
        case "debug", "slash-diag":
            DebugLog.log(.editor, "\(prefix) JS \(msgType.uppercased()): \(msg)")
        case "plugin-error", "unhandledrejection", "error":
            DebugLog.log(.editor, "\(prefix) JS ERROR: \(msg)")
        case "persisted":
            // t-c51215b8: a tripwire the page wants in the persisted log whatever categories are on (e.g. "[Rebuild] kept N user
            // blocks the push did not name", "[Retag] ...").
            DebugLog.alwaysPersisted("\(prefix) \(msg)")
        default:
            DebugLog.log(.editor, "\(prefix) JS \(msgType.uppercased()): \(msg)")
        }
    }

    /// Opens a URL from an editor `openURL` message (Cmd+click on links), restricted
    /// to a scheme allow-list.
    @MainActor
    func openExternalURL(_ urlString: String) {
        if let url = URL(string: urlString),
           let scheme = url.scheme?.lowercased(),
           ["http", "https", "mailto"].contains(scheme) {
            NSWorkspace.shared.open(url)
        }
    }

    /// Shows the "Table Truncated" warning toast for a paste that exceeded the
    /// 1000 row × 100 col limit.
    @MainActor
    func presentTableTruncatedNotice(rows: Int, cols: Int) {
        // Non-fading warning toast, not a sheet -- a toast never takes first responder, so the
        // focus-restoration call the old sheet-dismissal handler needed is gone too (see the
        // plan's coder note, t-15cb7dd8; CodeMirrorCoordinator+MessageDispatch's twin function
        // loses the same call).
        withAnimation {
            ToastCenter.shared.show(ToastFactory.tableTruncated(rows: rows, cols: cols))
        }
    }

    /// Handle footnote inserted notification from JS (slash command or evaluateJavaScript path).
    /// Milkdown deliberately omits the `onContentChange` call here — CodeMirror's counterpart
    /// calls it (and reads the raw, anchor-bearing content); that divergence is intentional
    /// (Milkdown has no anchor-stripping step), not a bug to unify.
    @MainActor
    func syncContentAfterFootnoteInsert(label: String) {
        guard let webView else { return }
        webView.evaluateJavaScript("window.FinalFinal.getContent()") { [weak self] result, _ in
            guard let self, let reply = result as? String else { return }
            let content = reply.contiguousUTF8Copy  // native text once, where it arrives (see `BlockSyncService.fetchContentFromWebView`)
            Task { @MainActor in
                self.lastPushedContent = content
                self.lastReceivedFromEditor = Date()
                self.contentBinding.wrappedValue = content
                NotificationCenter.default.post(
                    name: .footnoteInsertedImmediate, object: nil,
                    userInfo: ["label": label]
                )
            }
        }
    }

    // MARK: - Spellcheck

    @MainActor
    func performSpellcheckCheck(body: [String: Any]) {
        guard let segmentsData = body["segments"] as? [[String: Any]],
              let requestId = body["requestId"] as? Int else { return }
        let segments = parseSpellcheckSegments(segmentsData)
        self.spellcheckTask?.cancel()
        self.spellcheckTask = Task {
            let results = await SpellCheckService.shared.check(segments: segments)
            guard !Task.isCancelled else { return }
            self.deliverSpellcheckResults(results, requestId: requestId)
        }
    }

    func parseSpellcheckSegments(_ segmentsData: [[String: Any]]) -> [SpellCheckService.TextSegment] {
        segmentsData.compactMap { dict -> SpellCheckService.TextSegment? in
            guard let text = dict["text"] as? String,
                  let from = dict["from"] as? Int,
                  let toOffset = dict["to"] as? Int else { return nil }
            let blockId = dict["blockId"] as? Int
            return SpellCheckService.TextSegment(text: text, from: from, to: toOffset, blockId: blockId)
        }
    }

    @MainActor
    func deliverSpellcheckResults(_ results: [SpellCheckService.SpellCheckResult], requestId: Int) {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(results),
              let json = String(data: data, encoding: .utf8) else {
            DebugLog.log(.proofing, "[LT] DIAG delivery: JSON encode FAILED for \(results.count) results, requestId=\(requestId)")
            return
        }
        let escaped = json.escapedForJSTemplateLiteral
        DebugLog.log(.proofing, "[LT] DIAG delivery: sending requestId=\(requestId) results=\(results.count) jsonBytes=\(data.count)")
        self.webView?.evaluateJavaScript(
            "window.FinalFinal.setSpellcheckResults(\(requestId), JSON.parse(`\(escaped)`))"
        ) { _, error in
            if let error {
                DebugLog.log(
                    .proofing,
                    "[LT] DIAG delivery: evaluateJavaScript FAILED requestId=\(requestId) error=\(DebugLog.jsErrorSummary(error))")
            } else {
                DebugLog.log(.proofing, "[LT] DIAG delivery: evaluateJavaScript OK requestId=\(requestId)")
            }
        }
    }

}
