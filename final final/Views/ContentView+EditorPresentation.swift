//
//  ContentView+EditorPresentation.swift
//  final final
//
//  Detail/editor view presentation: the split view housing the editor and annotation
//  panel, and the WYSIWYG/source editor host with its focus-restoration and annotation
//  display-mode sync. Split out of ContentView+ContentRebuilding.swift to stay under the
//  file_length lint limit; pure move, no logic changes.
//

import SwiftUI
import WebKit

extension ContentView {
    @ViewBuilder
    var detailView: some View {
        HSplitView {
            // Main editor area
            VStack(spacing: 0) {
                // Find bar (shown above editor)
                if findBarState.isVisible {
                    FindBarView(state: findBarState, escapeLadder: escapeLadder)
                }

                editorView
                // Hide status bar in focus mode for distraction-free writing -- EXCEPT while
                // zoomed. Must-fix 3 (review-fix round): zoomed + Focus Mode hiding the status
                // bar + the Outline sidebar also hidden left zero visible exits from zoom (the
                // sidebar's ZoomBreadcrumb and this status bar's pill are the only two exit
                // affordances, and Focus Mode can hide both at once). Keeping the status bar
                // visible whenever zoomed guarantees the pill stays reachable without touching
                // Focus Mode's own hide-status-bar policy (EditorViewState+FocusMode.swift).
                if !editorState.focusModeHidesStatusBar || editorState.zoomedSectionId != nil {
                    StatusBar(editorState: editorState, onExitZoom: {
                        performUserZoomOut(reason: "user zoomed out (status bar)")
                    })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(themeManager.currentTheme.editorBackground)
            .background(EscapeLadderHost(context: escapeLadder))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("editor-area")

            // Annotation panel -- always mounted (not conditioned on isAnnotationPanelVisible):
            // HSplitView doesn't honor a SwiftUI insertion `.transition` on a conditionally
            // -mounted child, so AnnotationPanel itself animates its own width to/from zero
            // for show/hide instead -- see its `animateToggle`/`widthObserver` doc comments.
            AnnotationPanel(
                editorState: editorState,
                escapeLadder: escapeLadder,
                onScrollToAnnotation: { index, _ in
                    editorState.scrollToAnnotationIndex = index
                },
                onToggleCompletion: { annotation in
                    toggleAnnotationCompletion(annotation)
                },
                onUpdateAnnotationText: { annotation, newText in
                    handleAnnotationTextUpdate(annotation, newText: newText)
                },
                onCreateDocumentAnnotation: { type in
                    createDocumentAnnotation(type: type)
                },
                onDeleteDocumentAnnotation: { id in
                    deleteDocumentAnnotation(id: id)
                },
                onDeleteInlineAnnotation: { annotation in
                    deleteInlineAnnotation(annotation)
                }
            )
        }
    }

    /// Builds the JSON payload for `window.FinalFinal.setAnnotationDisplayModes()`, matching
    /// the shape `MilkdownCoordinator+Content.swift`'s `setAnnotationDisplayModes()` sends.
    ///
    /// Needed because a freshly-created WKWebView (WYSIWYG/Source mode switch, or a fresh
    /// instance claimed from `EditorPreloader`) starts its JS module state at the hardcoded
    /// defaults (all types "inline") — `annotationDisplayModesChanged` is only posted on
    /// `.onChange` of the preference, so an editor that already matches the current
    /// preference (nothing "changed" from SwiftUI's perspective) never receives it. Without
    /// this catch-up push, annotations created in that editor render inline until the user
    /// happens to toggle the setting again.
    private func annotationDisplayModesJSON(_ editorState: EditorViewState) -> String? {
        var modeDict: [String: String] = [:]
        for (type, mode) in editorState.annotationDisplayModes {
            modeDict[type.rawValue] = mode.rawValue
        }
        modeDict["__panelOnly"] = editorState.isPanelOnlyMode ? "true" : "false"
        modeDict["__hideCompletedTasks"] = editorState.hideCompletedTasks ? "true" : "false"
        guard let jsonData = try? JSONSerialization.data(withJSONObject: modeDict),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return nil }
        return jsonString
    }

    /// Gives a freshly claimed/created WebView native macOS keyboard focus, so
    /// Cmd-Z/Cmd-Shift-Z route through `UndoRedoCommands`'s `focusedWebView()` check
    /// (via `NSApp.keyWindow?.firstResponder`) as soon as the WebView is ready --
    /// without this, switching editor mode (WYSIWYG<->Source) via its keyboard
    /// shortcut leaves undo silently no-op'ing until the user clicks into the
    /// document, since the mode switch never otherwise hands the new WebView
    /// first-responder status. Same underlying gap the Find-bar fix closed
    /// (`FindBarState.swift`), different trigger.
    ///
    /// `onWebViewReady` can fire synchronously from `makeNSView` -- the preloaded-
    /// WebView path SwiftUI takes both on first editor creation and on every mode
    /// switch -- BEFORE SwiftUI has actually attached the returned view to the
    /// window, so `webView.window` is nil at that point and `makeFirstResponder`
    /// would silently fail if called inline. Defer to the next run-loop turn,
    /// where attachment has normally completed; if it still hasn't (window still
    /// nil), retry once more a turn later.
    ///
    /// The undo-mode-switch-focus investigation (2026-08) instrumented this path
    /// heavily and confirmed, across every probe sample, that this AppKit-level
    /// responder handoff was never the actual defect -- the real root cause was a
    /// content-push race in `CodeMirrorCoordinator.shouldPushContent` (see that
    /// type's settle-window guard). `applyFirstResponder`'s per-attempt outcome
    /// stays as permanent (not diagnostic-only) logging: cheap, and useful
    /// visibility into this codepath for any future focus-adjacent report.
    ///
    /// Phase C (focus-restoration audit) routed this call site through the shared
    /// `EditorFocusRestoration` helper, adding the `window.FinalFinal.focus()` DOM half here
    /// for the first time (previously AppKit-only). Defense-in-depth, not a bug fix -- the
    /// investigation above already ruled this path out -- and safe: idempotent, harmless
    /// no-op if `window.FinalFinal` isn't ready yet.
    @MainActor
    private func restoreEditorFocus(_ webView: WKWebView) {
        DispatchQueue.main.async { [weak webView] in
            guard let webView else { return }
            if webView.window != nil {
                applyFirstResponder(webView: webView, attempt: "first")
            } else {
                DispatchQueue.main.async { [weak webView] in
                    guard let webView, webView.window != nil else { return }
                    applyFirstResponder(webView: webView, attempt: "retry")
                }
            }
        }
    }

    /// Delegates to the shared `EditorFocusRestoration` helper (both focus halves — see its
    /// doc comment). The defer/retry wrapper above stays local to this call site: it exists
    /// only to work around a freshly-created WebView not yet attached to a window at
    /// `onWebViewReady` time, unrelated to the focus-halves logic itself.
    @MainActor
    private func applyFirstResponder(webView: WKWebView, attempt: String) {
        EditorFocusRestoration.restoreFocus(
            to: webView,
            context: "mode-switch attempt=\(attempt) mode=\(editorState.editorMode.rawValue)")
    }

    @ViewBuilder
    var editorView: some View {
        // Typewriter scrolling is the AND of Focus Mode being engaged and the persisted
        // setting. Reading the @Observable singleton HERE is what subscribes this body to
        // both: leaving Focus Mode mutates the observed store, this body re-evaluates, and
        // the plain `typewriterEnabled` value below changes. `updateNSView` runs no body, so
        // reading the manager inside the editors would subscribe to nothing.
        let typewriterConfig = FocusModeSettingsManager.shared.typewriterConfig
        let typewriterEnabled = editorState.focusModeEnabled && typewriterConfig.enabled
        // Wait for preload to complete before showing editor
        if !isEditorPreloadReady {
            // Minimal loading state - just a blank area with theme background
            Color.clear
                .task {
                    // Wait for preload with 2 second timeout
                    _ = await EditorPreloader.shared.waitUntilReady(timeout: 2.0)
                    isEditorPreloadReady = true
                }
        } else {
            // Toggle between MilkdownEditor (WYSIWYG) and CodeMirrorEditor (source)
            // Anchors are injected when switching to source, extracted when switching back
            if editorState.editorMode == .wysiwyg {
                MilkdownEditor(
                    content: $editorState.content,
                    focusModeEnabled: $editorState.focusModeEnabled,
                    typewriterEnabled: typewriterEnabled,
                    typewriterLineOffset: typewriterConfig.lineOffset,
                    cursorPositionToRestore: $cursorPositionToRestore,
                    scrollToOffset: $editorState.scrollToOffset,
                    scrollToBlockId: $editorState.scrollToBlockId,
                    scrollToAnnotationIndex: $editorState.scrollToAnnotationIndex,
                    isResettingContent: $editorState.isResettingContent,
                    contentState: editorState.contentState,
                    isZoomingContent: editorState.isZoomingContent,
                    contentGeneration: editorState.contentGeneration,
                    pollCacheResetGeneration: editorState.pollCacheResetGeneration,
                    windowToken: editorState.windowToken,
                    themeCSS: currentThemeCSS,
                    onContentChange: { newContent, wasUndo in
                        // Content change handling - could trigger outline parsing here.
                        // CORRECTED COMMENT (judge review, M1): this closure is NOT a no-op
                        // for content assignment -- MilkdownCoordinator's handleContentPush
                        // (MilkdownCoordinator+MessageHandlers.swift) sets
                        // `self.contentBinding.wrappedValue = content` ONE LINE before
                        // calling this closure, and that binding IS `$editorState.content`
                        // (see this MilkdownEditor's `content:` argument above) -- so
                        // `editorState.content` genuinely is reassigned here, on every
                        // accepted content push, same as CodeMirror's closure. (An EARLIER
                        // version of this comment wrongly claimed otherwise.)
                        //
                        // P3 §4d (undo-mode-switch-focus second timing gap, M1 token
                        // design): constructs/refreshes the shared suppression token when
                        // this push was an undo, or explicitly invalidates a stale token
                        // when a genuinely new (non-undo) edit's content no longer matches
                        // it -- see EditorViewState.ReconcileSuppression's doc comment for
                        // why a plain Bool couldn't serve both this closure's own fast
                        // consumer (ViewNotificationModifiers.handleContentChange) and the
                        // slow one (ContentView+ProjectLifecycle's onSectionsUpdated,
                        // gated behind the page's next block report being applied).
                        //
                        // The whole body is `EditorViewState.richTextReportAccepted` (EditorViewState+RebuildMerge.swift) so a unit test can run
                        // it: t-ba597502 (fix B) records the text the page just sent (the binding took it one line before this closure ran)
                        // and forgets any report the page sent that was refused; then the P3 §4d suppression token above.
                        editorState.richTextReportAccepted(newContent, wasUndo: wasUndo)
                    },
                    onStatsChange: { words, characters in
                        editorState.updateStats(words: words, characters: characters)
                    },
                    onSectionChange: { title in
                        editorState.currentSectionName = title
                    },
                    onCursorPositionSaved: { position in
                        cursorPositionToRestore = position
                    },
                    onSectionIdChange: { blockId, title in
                        editorState.setCurrentSectionId(blockId: blockId, title: title)
                    },
                    onSelectionChange: { text in
                        editorState.updateSelection(text)
                    },
                    onContentAcknowledged: {
                        // Called when WebView confirms content was set
                        // Used for acknowledgement-based synchronization during zoom
                        editorState.acknowledgeContent()
                    },
                    onContentPushDropped: {
                        // t-ba597502 (fix B): the page reported text Swift refused while a rebuild or transition ran; the merged text the
                        // rebuild then assigns carries it, so its footnote check must run (EditorViewState+RebuildMerge.swift).
                        editorState.notePageReportDropped()
                    },
                    onWebViewReady: { webView in
                        findBarState.activeWebView = webView
                        structuralUndoController.activeWebView = webView
                        escapeLadder.activeWebView = webView
                        // A WebView swap (project switch, editor-mode toggle, zoom-mode content
                        // reset) can happen mid-IME-composition, before the old WebView's own
                        // `compositionend` ever fires -- without this reset, `isComposing` would
                        // stay stuck `true` forever on this (longer-lived) context, making Esc a
                        // total no-op for the rest of the window's life with no visible cause.
                        escapeLadder.isComposing = false
                        restoreEditorFocus(webView)
                        // Sync current annotation display state - see annotationDisplayModesJSON's
                        // doc comment for why this fresh WebView wouldn't otherwise learn it.
                        if let json = annotationDisplayModesJSON(editorState) {
                            webView.evaluateJavaScript("window.FinalFinal.setAnnotationDisplayModes(\(json))") { _, _ in }
                        }
                        // Configure BlockSyncService with the WebView
                        if let db = documentManager.projectDatabase,
                           let pid = documentManager.projectId {
                            blockSyncService.configure(database: db, projectId: pid, webView: webView)
                            blockSyncService.editorState = editorState
                            // Phase 5 job A10: a page a switch to Rich Text filled before the flip already holds its text and ids
                            // (EditorViewState+SwitchTransition.swift); the switch carries the typing and ends `.editorTransition` itself.
                            if editorState.transitionHolds.preparedRichTextPage {
                                editorState.transitionHolds.preparedRichTextPage = false
                                return
                            }
                            // Prevent updateNSView race during initial content push
                            editorState.isResettingContent = true
                            // Atomic push: content + block IDs in one JS call (no temp ID warnings)
                            Task {
                                // Phase 5 job A10: under the legacy switch (`FF_UI_TESTING_LEGACY_TRANSITION=switch`) the transition hold
                                // (`FF_UI_TESTING_TRANS_HOLD_MS`) sits here, between the flip and the page's text, where today's switch loses typing.
                                if editorState.contentState == .editorTransition, TestMode.isUITestingLegacyTransition(for: .modeSwitch) {
                                    await TestMode.holdTransition("switch to rich text (legacy)")
                                }
                                if let result = fetchBlocksWithIds() {
                                    await blockSyncService.setContentWithBlockIds(
                                        markdown: result.markdown, blockIds: result.blockIds,
                                        imageMeta: result.imageMeta,
                                        cursorBoundary: result.bibBoundaryIndex,
                                        cursorBoundaryEnd: result.bibBoundaryEndIndex,
                                        expectedBlocks: result.expectedBlocks,
                                        managedBlockIds: result.managedBlockIds,
                                        zoomMode: editorState.zoomedSectionIds != nil)
                                    // Always sync editorState.content to DB-assembled markdown.
                                    // Without this, updateNSView sees editorState.content (e.g. 1748 chars)
                                    // ≠ lastPushedContent (1747 chars) and re-pushes WITHOUT block IDs,
                                    // destroying all real UUIDs (causing mass deletes).
                                    editorState.content = result.markdown
                                    editorState.noteSwiftCopyReplaced()   // round 3: the footnote service forgets its posted text
                                }
                                editorState.isResettingContent = false
                                // End of a switch to Rich Text: the editor now holds its content (or there was none to set), so
                                // .editorTransition ends here, on both paths above. Only if still in
                                // that state: this closure also runs for project open, which owns its own state. Zoom never reaches
                                // it: zoom pushes through plain setContent on the editor that is already mounted.
                                // Replaces the fixed 1.5 s wait that used to end the transition in ViewNotificationModifiers.swift.
                                if editorState.contentState == .editorTransition {
                                    editorState.contentState = .idle
                                }
                            }
                        }
                    }
                )
            } else {
                CodeMirrorEditor(
                    content: $editorState.sourceContent,
                    focusModeEnabled: $editorState.focusModeEnabled,
                    typewriterEnabled: typewriterEnabled,
                    typewriterLineOffset: typewriterConfig.lineOffset,
                    cursorPositionToRestore: $cursorPositionToRestore,
                    scrollToOffset: $editorState.scrollToOffset,
                    scrollToAnnotationIndex: $editorState.scrollToAnnotationIndex,
                    isResettingContent: $editorState.isResettingContent,
                    pendingImageMeta: $editorState.pendingImageMeta,
                    contentState: editorState.contentState,
                    isZoomingContent: editorState.isZoomingContent,
                    contentGeneration: editorState.contentGeneration,
                    pollCacheResetGeneration: editorState.pollCacheResetGeneration,
                    windowToken: editorState.windowToken,
                    forcedPushGeneration: editorState.forcedPushGeneration,
                    themeCSS: currentThemeCSS,
                    onContentChange: { newContent, wasUndo in
                        // DERIVED REFRESH (default): mirrors CodeMirror's OWN just-reported
                        // content back into Swift state -- never a push INTO the editor, so
                        // the settle-window guard is moot here (shouldPushContent's identical-
                        // content check already no-ops since this IS what CodeMirror has).
                        // Round M1 measurement (MdSpeed.swift): the whole closure and each part are `md-speed ... onContentChange*` spans.
                        let onContentChangeSpan = MdSpeed.span("onContentChange")
                        defer { onContentChangeSpan.end() }

                        // Update sourceContent with raw content (including anchors)
                        // This keeps anchors in sync for mode switch
                        MdSpeed.timed("onContentChange.sourceContent") { editorState.sourceContent = newContent }

                        // Strip anchors and bibliography marker FIRST -- the token's
                        // contentHash must match what .onChange(of: editorState.content)
                        // will actually see (the STRIPPED string below), not the raw
                        // `newContent` (which still has anchors) -- otherwise the
                        // content-sync consumer's hash check in
                        // ViewNotificationModifiers.handleContentChange could never match.
                        // t-2fbe4c9b: the parse memo's background task may already have made exactly this text's stripped form
                        // (looked up by the raw text, byte for byte); a miss strips here, as before.
                        let remembered = editorState.scanMemo.stripped(forRaw: newContent)
                        let cleanContent = MdSpeed.timed("onContentChange.stripSectionAnchors") {
                            remembered ?? sectionSyncService.stripSectionAnchors(from: newContent)
                        }
                        let strippedContent = MdSpeed.timed("onContentChange.stripBibliographyMarker") {
                            remembered ?? SectionSyncService.stripBibliographyMarker(from: cleanContent)
                        }

                        // The rest of the body is `EditorViewState.sourceReportAccepted` (EditorViewState+RebuildMerge.swift) so a unit test can
                        // run it, in this order: the P3 §4d token (undo-mode-switch-focus second timing gap, M1 design) BEFORE `content` is
                        // reassigned, so it's already in place by the time .onChange(of: editorState.content) fires and consumes it -- see
                        // EditorViewState.ReconcileSuppression's doc comment for the full two-consumer rationale; then the `content`
                        // assignment; then t-ba597502 (fix B)'s record of the page's own report.
                        editorState.sourceReportAccepted(strippedContent, wasUndo: wasUndo)
                    },
                    onStatsChange: { words, characters in
                        editorState.updateStats(words: words, characters: characters)
                    },
                    onSectionChange: { title in
                        editorState.currentSectionName = title
                    },
                    onCursorPositionSaved: { position in
                        cursorPositionToRestore = position
                    },
                    onSectionIdChange: { blockId, title in
                        editorState.setCurrentSectionId(blockId: blockId, title: title)
                    },
                    onSelectionChange: { text in
                        editorState.updateSelection(text)
                    },
                    onContentAcknowledged: {
                        editorState.acknowledgeContent()
                    },
                    onWebViewReady: { webView in
                        findBarState.activeWebView = webView
                        structuralUndoController.activeWebView = webView
                        escapeLadder.activeWebView = webView
                        // A WebView swap (project switch, editor-mode toggle, zoom-mode content
                        // reset) can happen mid-IME-composition, before the old WebView's own
                        // `compositionend` ever fires -- without this reset, `isComposing` would
                        // stay stuck `true` forever on this (longer-lived) context, making Esc a
                        // total no-op for the rest of the window's life with no visible cause.
                        escapeLadder.isComposing = false
                        restoreEditorFocus(webView)
                        // Phase 4a: the freshly-mounted Markdown editor is about to be handed its text (`batchInitialize`),
                        // which comes from the stored rows, and the per-block Markdown writer needs a writer on the queue.
                        prepareMarkdownBlockWriter()
                        // t-633df056 (Phase 5 job A5): the three pointers above now name this page and the writer is on the queue, so a
                        // Markdown section command pressed since the switch (held in `awaitMarkdownPage`, EditorViewState+
                        // MarkdownPageReadiness.swift) may go on; it resumes in a later turn, after `batchInitialize` below has queued
                        // the page's text (the page's calls run in order).
                        editorState.markMarkdownPageReady()
                        // Sync current annotation display state - see annotationDisplayModesJSON's
                        // doc comment for why this fresh WebView wouldn't otherwise learn it.
                        if let json = annotationDisplayModesJSON(editorState) {
                            webView.evaluateJavaScript("window.FinalFinal.setAnnotationDisplayModes(\(json))") { _, _ in }
                        }
                        // Push image metadata for width display in CodeMirror previews
                        if let result = fetchBlocksWithIds() {
                            let metaArray = result.imageMeta.compactMap { meta -> [String: Any]? in
                                guard let width = meta.width, let src = meta.src else { return nil }
                                return ["src": src, "width": width]
                            }
                            if !metaArray.isEmpty,
                               let data = try? JSONSerialization.data(withJSONObject: metaArray),
                               let json = String(data: data, encoding: .utf8) {
                                webView.evaluateJavaScript("window.FinalFinal.setImageMeta(\(json))")
                            }
                        }
                    },
                    onContentRecompute: {
                        // DERIVED (not intentional replacement): re-invokes the real
                        // recomputation against NOW-current editorState.content, called by
                        // the Coordinator's settle-window-suppressed-push retry timer
                        // (undo-mode-switch-focus fix, must-fix F2). Never a stale replay.
                        updateSourceContentIfNeeded()
                    },
                    onSwiftContentPushed: { pushedText in
                        // Phase 4a: Swift just put `pushedText` into CodeMirror (every Swift-side push goes through
                        // `CodeMirrorCoordinator.setContent`), so the per-block Markdown writer compares with the
                        // stored rows from here. Never called for the user's own typing.
                        editorState.markdownWriter.noteLoaded(text: pushedText, pid: editorState.currentProjectId)
                    },
                    onContentPushDropped: {
                        // t-4a8fd8af (O29): typed text the content record will not see; the writer owes a pull of the live text.
                        noteMarkdownContentPushDropped()
                        editorState.notePageReportDropped()   // t-ba597502 (fix B): the same record the Rich Text editor keeps, for consistency
                    },
                    isReconciliationPending: {
                        // P2 (undo-mode-switch-focus second timing gap): consulted by
                        // shouldPushContent to extend its settle window while a
                        // content-triggered reconciliation is actually in flight.
                        sectionSyncService.isSyncPending
                    }
                )
            }
        }
    }
}
