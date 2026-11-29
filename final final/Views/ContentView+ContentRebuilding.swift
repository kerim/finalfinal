//
//  ContentView+ContentRebuilding.swift
//  final final
//
//  Content rebuilding, zoom filtering, and annotation handlers. Detail/editor view
//  presentation lives in ContentView+EditorPresentation.swift.
//

import SwiftUI

extension ContentView {
    /// Image metadata for passing to JS setContentWithBlockIds
    struct ImageBlockMeta {
        let id: String
        let width: Int?
        let caption: String?
        let alt: String?
        let src: String?
    }

    /// Assembled content for an atomic content+ID push: the markdown plus everything the
    /// editor needs to stay aligned with it. Every call site reads these by label, so this
    /// replaced the original five-member return tuple without touching any of them.
    struct BlockFetchResult {
        let markdown: String
        let blockIds: [String]
        let imageMeta: [ImageBlockMeta]
        let bibBoundaryIndex: Int?
        /// Node index one PAST the last bibliography block (nil iff `bibBoundaryIndex` is nil).
        /// Companion end bound for `bibBoundaryIndex`: together they mark the bibliography
        /// section's [start, end) range, so the JS-side cursor clamp can tell "inside the
        /// section" apart from "in real trailing content after it" — see
        /// `BlockParser.lastBibliographyNodeIndex`'s doc comment.
        let bibBoundaryEndIndex: Int?
        let expectedBlocks: [BlockParser.BlockAlignmentMeta]
        /// Ids of every block flagged `isBibliography` or `isNotes` (Block.swift) — the
        /// auto-generated Bibliography/Notes heading and its body content. Threaded through
        /// `BlockSyncService.setContentWithBlockIds`'s `managedBlockIds` option so the web side
        /// can mark those headings `data-managed`, which styles.css's ⌘-hover heading-zoom hint
        /// then excludes — mirrors `HeadingZoomClickRouter.decide`'s own
        /// `section.isBibliography || section.isNotes` "managed section" check.
        let managedBlockIds: Set<String>

        /// The push `fetchBlocksWithIds` builds from the rows it read (already zoom-filtered when zoomed). Split out of
        /// `fetchBlocksWithIds` with no change of behaviour (break-zoom-notes P-B0) so a test can build the very push a Notes or
        /// Bibliography rebuild sends from a test database's rows (BreakNotesGoldenTests writes it for the web replay test).
        static func make(from blocks: [Block]) -> BlockFetchResult {
            let sorted = blocks.sorted { a, b in
                let aKey = (a.sortOrder, a.blockType == .heading ? 0 : 1)
                let bKey = (b.sortOrder, b.blockType == .heading ? 0 : 1)
                return aKey < bKey
            }
            // assembleMarkdownForEditor (not plain assembleMarkdown): this markdown becomes
            // editorState.content, which flushContentToDatabase() reparses before every PDF
            // export — it must carry the bibliography-end terminator when the doc ends in
            // bibliography content, or trailing user text silently gets flagged and dropped.
            let markdown = BlockParser.assembleMarkdownForEditor(from: sorted)
            // Single call produces both the id array and its expected-metadata array from the
            // SAME iteration, so the two cannot drift apart in count/order (see alignmentPairs).
            let pairs = BlockParser.alignmentPairs(sorted)
            let ids = pairs.map { $0.id }
            let expectedBlocks = pairs.map { $0.meta }

            // Collect image metadata for figure nodes (width/caption/alt persistence)
            let imageMeta = sorted
                .filter { $0.blockType == .image }
                .map { ImageBlockMeta(id: $0.id, width: $0.imageWidth, caption: $0.imageCaption, alt: $0.imageAlt, src: $0.imageSrc) }

            let bibBoundaryIndex = BlockParser.firstBibliographyNodeIndex(sorted)
            let bibBoundaryEndIndex = BlockParser.lastBibliographyNodeIndex(sorted)
            let managedBlockIds = Set(sorted.filter { $0.isBibliography || $0.isNotes }.map { $0.id })

            DebugLog.log(.bib, "[fetchBlocksWithIds] bibBoundaryIndex=\(String(describing: bibBoundaryIndex)) "
                + "bibBoundaryEndIndex=\(String(describing: bibBoundaryEndIndex)) "
                + "blockCount=\(sorted.count) idCount=\(ids.count)")

            return BlockFetchResult(
                markdown: markdown, blockIds: ids, imageMeta: imageMeta,
                bibBoundaryIndex: bibBoundaryIndex, bibBoundaryEndIndex: bibBoundaryEndIndex,
                expectedBlocks: expectedBlocks, managedBlockIds: managedBlockIds)
        }
    }

    /// Fetch blocks from DB and return assembled markdown + ordered block IDs + image metadata
    /// Used for atomic content+ID pushes (bibliography rebuild, etc.)
    func fetchBlocksWithIds() -> BlockFetchResult? {
        guard let db = documentManager.projectDatabase,
              let pid = documentManager.projectId else { return nil }

        do {
            let allBlocks: [Block]
            if let zoomedIds = editorState.zoomedSectionIds {
                let blocks = try db.fetchBlocks(projectId: pid)
                allBlocks = filterBlocksForZoom(blocks, zoomedIds: zoomedIds, zoomedBlockRange: editorState.zoomedBlockRange)
            } else {
                allBlocks = try db.fetchBlocks(projectId: pid)
            }
            return BlockFetchResult.make(from: allBlocks)
        } catch {
            return nil
        }
    }

    /// Filter blocks to only those within zoomed heading ranges
    func filterBlocksForZoom(
        _ blocks: [Block],
        zoomedIds: Set<String>,
        zoomedBlockRange: (start: Double, end: Double?)? = nil
    ) -> [Block] {
        Self.filterBlocksForZoomStatic(blocks, zoomedIds: zoomedIds, zoomedBlockRange: zoomedBlockRange)
    }

    /// Range-based zoom filtering: keep the non-bibliography blocks whose sortOrder falls inside
    /// the zoomed range. Split out of `filterBlocksForZoomStatic` so that function's branch count
    /// stays under the complexity limit; behaviour is unchanged.
    private static func blocksInZoomRange(
        _ blocks: [Block],
        range: (start: Double, end: Double?)
    ) -> [Block] {
        blocks.sorted { $0.sortOrder < $1.sortOrder }.filter { block in
            guard !block.isBibliography else { return false }
            guard block.sortOrder >= range.start else { return false }
            if let end = range.end { guard block.sortOrder < end else { return false } }
            return true
        }
    }

    /// Static version of filterBlocksForZoom for use from static methods.
    /// Prefers range-based filtering when available (handles new sections created during zoom).
    /// Falls back to ID-based filtering when range is not available.
    static func filterBlocksForZoomStatic(
        _ blocks: [Block],
        zoomedIds: Set<String>,
        zoomedBlockRange: (start: Double, end: Double?)? = nil
    ) -> [Block] {
        // Prefer range-based filtering when available (handles new sections during zoom)
        if let range = zoomedBlockRange {
            return blocksInZoomRange(blocks, range: range)
        }

        // Fall back to ID-based filtering
        let sortedBlocks = blocks.sorted { $0.sortOrder < $1.sortOrder }
        var includeBlocks: [Block] = []
        var inZoomedRange = false
        var currentZoomedLevel: Int?

        for block in sortedBlocks {
            if block.isOutlineHeading || block.isPseudoSection {
                if zoomedIds.contains(block.id) {
                    inZoomedRange = true
                    currentZoomedLevel = block.headingLevel
                    includeBlocks.append(block)
                    continue
                } else if inZoomedRange {
                    if let level = currentZoomedLevel, let blockLevel = block.headingLevel, blockLevel <= level {
                        inZoomedRange = false
                        currentZoomedLevel = nil
                        continue
                    }
                }
            }

            if inZoomedRange && !block.isBibliography {
                includeBlocks.append(block)
            }
        }

        return includeBlocks
    }

    /// Updates sourceContent from current content when in source mode
    /// Recalculates section offsets and injects anchors/bibliography markers
    ///
    /// - Parameter intentionalReplacement: pass `true` when this call is a deliberate,
    ///   one-time content replacement the CodeMirror coordinator's settle-window guard
    ///   must apply unconditionally (zoom transitions, project switch/open, structural
    ///   undo/redo restores) rather than treat as a derived/background refresh that could
    ///   land mid-typing and silently take a user's undo history with it (undo-mode-
    ///   switch-focus root cause -- see CodeMirrorCoordinator.shouldPushContent). Defaults
    ///   to `false` (DERIVED REFRESH) -- every call site below is classified in its own
    ///   one-line comment; when genuinely unsure, this default is the safe choice, since a
    ///   wrongly-guarded intentional push only delays (via the deferred-recompute retry),
    ///   never drops, the content.
    func updateSourceContentIfNeeded(intentionalReplacement: Bool = false) {
        guard editorState.editorMode == .source else { return }
        if intentionalReplacement {
            editorState.forcedPushGeneration += 1
        }

        // Get non-bibliography sections in sort order
        let sectionsForAnchors = editorState.sections
            .filter { !$0.isBibliography }
            .sorted { $0.sortOrder < $1.sortOrder }

        // Compute offsets from blocks (same data that produced editorState.content)
        var adjustedSections: [SectionViewModel] = []
        if let db = documentManager.projectDatabase,
           let pid = documentManager.projectId {
            do {
                let fetchedBlocks: [Block]
                if let zoomedIds = editorState.zoomedSectionIds {
                    let allBlocks = try db.fetchBlocks(projectId: pid)
                    fetchedBlocks = filterBlocksForZoom(
                        allBlocks, zoomedIds: zoomedIds,
                        zoomedBlockRange: editorState.zoomedBlockRange)
                } else {
                    fetchedBlocks = try db.fetchBlocks(projectId: pid)
                }

                // Build block-ID → Character offset map
                // MUST stay in sync with BlockParser.assembleMarkdown filtering: sorted with the same tie-breaking
                // (a heading before a non-heading at the same sortOrder), empty fragments dropped. One shared
                // function (Phase 4a) -- the per-block Markdown writer aligns the stored rows in the same order.
                let nonEmpty = MarkdownBlockDiff.assemblyOrderedNonEmpty(fetchedBlocks)
                var blockOffset: [String: Int] = [:]
                var offset = 0
                for (i, block) in nonEmpty.enumerated() {
                    if i > 0 { offset += 2 }  // "\n\n" separator
                    blockOffset[block.id] = offset
                    offset += block.markdownFragment.count
                }

                for section in sectionsForAnchors {
                    if let off = blockOffset[section.id] {
                        adjustedSections.append(section.withUpdates(startOffset: off))
                    }
                }
            } catch { }
        }

        let withAnchors = sectionSyncService.injectSectionAnchors(
            markdown: editorState.content,
            sections: adjustedSections
        )
        editorState.sourceContent = sectionSyncService.injectBibliographyMarker(
            markdown: withAnchors,
            sections: editorState.sections
        )
    }

    /// Toggle annotation completion and update both markdown and database
    func toggleAnnotationCompletion(_ annotation: AnnotationViewModel) {
        // Toggle local state
        annotation.isCompleted.toggle()

        // Document-level: DB-only update (no markdown to modify) -- NOT a barrier (plan §2's
        // hazard table): it never touches editor content, so it's invisible to both the doc
        // and outside the timeline's concern entirely.
        if annotation.isDocumentLevel {
            if let db = documentManager.projectDatabase {
                try? db.updateAnnotationCompletion(id: annotation.id, isCompleted: annotation.isCompleted)
            }
            return
        }

        // Barrier (see docs/architecture/unified-undo.md's Barriers section): this
        // inline (content-mutating) branch rewrites editorState.content directly, outside the
        // structural-op checkpoint machinery -- a structural undo landing after this could
        // revert the toggle along with whatever it's actually undoing.
        unifiedUndoService.invalidateAll(reason: "inline annotation completion toggled")

        // Update markdown content
        editorState.content = annotationSyncService.updateTaskCompletion(
            in: editorState.content,
            at: annotation.charOffset,
            isCompleted: annotation.isCompleted
        )
        editorState.noteSwiftCopyReplaced()   // round 3: Swift's copy replaced; the footnote service forgets its posted renumber

        // Database will be updated via sync service when content changes
    }

    /// Handle annotation text update from sidebar editing
    func handleAnnotationTextUpdate(_ annotation: AnnotationViewModel, newText: String) {
        // Document-level: DB-only update (no markdown to modify) -- NOT a barrier, same
        // reasoning as toggleAnnotationCompletion's document-level branch above.
        if annotation.isDocumentLevel {
            if let db = documentManager.projectDatabase {
                try? db.updateAnnotationText(id: annotation.id, text: newText)
            }
            annotation.text = newText
            return
        }

        // Barrier (see docs/architecture/unified-undo.md's Barriers section): this
        // inline (content-mutating) branch rewrites editorState.content directly, outside the
        // structural-op checkpoint machinery -- same reasoning as
        // toggleAnnotationCompletion's inline branch above.
        unifiedUndoService.invalidateAll(reason: "inline annotation text edited")

        // 1. Suppress sync via content state to prevent feedback loop
        editorState.contentState = .annotationEdit

        // 2. Reconstruct markdown with new text
        let result = annotationSyncService.replaceAnnotationText(
            in: editorState.content,
            annotationId: annotation.id,
            oldCharOffset: annotation.charOffset,
            annotationType: annotation.type,
            oldText: annotation.text,
            newText: newText,
            isCompleted: annotation.isCompleted
        )

        // 3. Update database atomically (text + charOffset)
        if let db = documentManager.projectDatabase {
            do {
                try db.updateAnnotation(
                    id: annotation.id,
                    text: newText,
                    charOffset: result.newCharOffset
                )
            } catch {
                DebugLog.log(.bib, "[ContentView] Error updating annotation: \(error.localizedDescription)")
            }
        }

        // 4. Update local view model
        annotation.text = newText
        annotation.charOffset = result.newCharOffset

        // 5. Push to editor
        editorState.content = result.markdown
        editorState.noteSwiftCopyReplaced()   // round 3: Swift's copy replaced; the footnote service forgets its posted renumber

        // 6. Re-enable sync after delay
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            editorState.contentState = .idle
        }
    }

    // MARK: - Document-Level Annotations

    /// Create a document-level annotation (not anchored to markdown)
    func createDocumentAnnotation(type: AnnotationType) {
        guard let db = documentManager.projectDatabase,
              let cid = documentManager.contentId else { return }

        do {
            let annotation = try db.insertDocumentAnnotation(contentId: cid, type: type, text: "")
            editorState.pendingEditAnnotationId = annotation.id
            editorState.isDocumentNotesCollapsed = false
        } catch {
            DebugLog.log(.bib, "[ContentView] Error creating document annotation: \(error.localizedDescription)")
        }
    }

    /// Delete a document-level annotation (DB-only, no markdown rewrite). Tier 1: quiet, no
    /// confirmation (UX contract §3/D3) -- routed through
    /// `StructuralUndoController.performDocumentNoteDelete` so ⌘Z brings it back and ⇧⌘Z
    /// removes it again (see docs/architecture/unified-undo.md's "Tracked entries for
    /// DB-only mutations" subsection for why a tracked timeline entry, not a barrier, is the
    /// correct mechanism for this DB-only mutation).
    func deleteDocumentAnnotation(id: String) {
        Task {
            await structuralUndoController.performDocumentNoteDelete(id: id)
            // A SwiftUI Button (the card's ×) becomes first responder on click, which sends
            // ⌘Z down the documented silent-no-op nil-target path (UndoRedoCommands.
            // focusedWebView()) -- restore focus to the editor so ⌘Z immediately after this
            // click routes to the just-recorded entry, same as every other panel-card delete.
            EditorFocusRestoration.restoreFocus(
                to: structuralUndoController.activeWebView,
                context: "annotation-panel delete")
        }
    }

    /// Delete an inline annotation from its panel card (UX contract §3/D3: tier 1, quiet,
    /// undoable). Dispatches the SAME transaction the popup's Delete button and the
    /// Backspace/Delete keymap use (`buildAnnotationDeleteTransaction`, web-side), through the
    /// live editor's own bridge -- it lands as a real editor transaction, so the editor's own
    /// text-undo history undoes it, exactly like a citation delete.
    ///
    /// No `invalidateAll` call here: unlike `toggleAnnotationCompletion`/
    /// `handleAnnotationTextUpdate`'s inline branches (which rewrite `editorState.content`
    /// directly from Swift, outside the checkpoint machinery, and so must barrier), this route
    /// never touches `editorState.content` -- the transaction lands inside the web editor,
    /// where document-equality routing already governs safely on its own.
    ///
    /// Review round fix (must-fix 1): `index` alone is a STALE reference the instant it's
    /// computed -- it comes from `editorState.annotations`, a DB-observed list synced via
    /// `AnnotationSyncService` on a ~500ms debounce, while `window.FinalFinal.
    /// deleteInlineAnnotation` re-scans the LIVE document positionally with no identity check.
    /// Two quick deletes inside that debounce window can desync the panel's index from the
    /// live document, silently deleting the WRONG annotation. `type`/`text` are threaded
    /// through alongside the index (same identity fields `getAnnotations()` already returns on
    /// both editors) so the JS side can verify the node at `index` actually matches before
    /// deleting, and fall back to a unique type+text re-scan -- refusing rather than guessing --
    /// on mismatch. Mirrors the verify-before-acting pattern `performDocumentNoteDelete`
    /// already uses for Document Note deletes.
    func deleteInlineAnnotation(_ annotation: AnnotationViewModel) {
        // Review round fix (must-fix 2): every other document-mutating bridge call in
        // `StructuralUndoController` is gated on `isPerforming` (H7's mutual-exclusion latch) --
        // this one wasn't. A structural op mid-flight can swap the live document (checkpoint
        // capture, content push, postOpDoc finalize) out from under a concurrent JS-side
        // positional delete; refusing while an op is in flight matches every sibling call.
        guard !structuralUndoController.isPerforming else { return }
        guard let webView = structuralUndoController.activeWebView else { return }
        // Index WITHIN the inline-only list -- matches the ordering the JS bridge functions
        // (getAnnotations()/scrollToAnnotation()/deleteInlineAnnotation()) use, which never
        // include Document Notes (DB-only rows, never part of the document text). Routed
        // through the shared `inlineAnnotationIndex(of:)` helper (EditorViewState+Annotations
        // .swift) rather than duplicating the filter here, so the tap-to-scroll path
        // (AnnotationPanel.swift) and this delete path can never drift apart on how the index
        // is computed.
        guard let index = editorState.inlineAnnotationIndex(of: annotation) else { return }

        let expectedType = annotation.type.rawValue.escapedForJSTemplateLiteral
        let expectedText = annotation.text.escapedForJSTemplateLiteral
        webView.evaluateJavaScript(
            "window.FinalFinal.deleteInlineAnnotation(\(index), `\(expectedType)`, `\(expectedText)`)"
        ) { result, error in
            if let error {
                DebugLog.log(.undo, "[ContentView] deleteInlineAnnotation JS call errored: \(error.localizedDescription)")
            } else if (result as? Bool) != true {
                let reason = "[ContentView] deleteInlineAnnotation refused -- index \(index) didn't match "
                    + "id=\(annotation.id) type=\(annotation.type.rawValue) and no unique type+text match was found"
                DebugLog.log(.undo, reason)
            }
        }
        EditorFocusRestoration.restoreFocus(to: webView, context: "annotation-panel delete")
    }

    // MARK: - Zoomed Footnote Insertion

    /// Phase 2 (t-94369a83), §2.4: the write (`commitImmediateInsertion`) is now async
    /// -- routed through the ordered system-write queue -- so this function's tail can
    /// no longer assume the insert has already landed by the time it runs, the way the
    /// old fully-synchronous `handleImmediateInsertion` let it. `flushContentToDatabase()`/
    /// `syncMiniNotesBackPublic`/`beginImmediateInsertion()` stay synchronous and
    /// unchanged, at the original call point; everything from the commit onward moves
    /// into the `Task` below and is built from a FRESH post-commit read of the editor
    /// (`fresh`), never from pre-wait `editorState.content` -- this is what closes the
    /// actual bug: without it, this tail would rebuild the zoomed Notes view from
    /// content that predates the write and can drop whatever the user typed during the
    /// wait.
    func handleZoomedFootnoteInsertion(label: String, projectId: String) {
        // A close / project switch / quit holds the editor (t-94369a83 3a-1b, round C4, item 23): this path
        // writes outside the ordered queue (`flushContentToDatabase`, `syncMiniNotesBackPublic`), so it must not
        // START inside the window. The label is kept (deferred, not dropped); a cancelled lifecycle re-posts it
        // (round C5a), a completed one drops it (round C5b). `handleFootnoteInsertedImmediate` already defers
        // before it routes here; this guard covers any other caller.
        guard editorState.activeLifecycle == nil else {
            editorState.pendingFootnoteLabels.enqueue(label)
            DebugLog.log(.footnotes, "[ContentView] handleZoomedFootnoteInsertion: deferred " +
                "(close/switch/quit in progress) label=\(label)")
            return
        }
        // Captured BEFORE the async gap so the re-check after the commit below can
        // tell whether zoom or the active project changed while it was in flight.
        let zoomedSectionIdAtStart = editorState.zoomedSectionId

        // Unlike the other three `.bibliographyUpdate` sites, this path does not `flushForDatabaseRebuild()`: it flushes
        // the already-cached `editorState.content` string straight to the database below
        // (`flushContentToDatabase()` is synchronous and calls into `BlockParser`/GRDB only).
        // Flush current editor content to DB before modifying
        // Does not wait for a pending section-delete job (plan D7): zoomed only. Delete Section is refused while zoomed, and
        // zooming in already waited for every delete job queued before it.
        editorState.flushContentToDatabase()

        // Sync mini Notes definitions back to DB BEFORE creating new definition
        // (preserves user edits to existing definitions made during this zoom session)
        let (_, existingMiniNotes) = SectionSyncService.stripZoomNotes(from: editorState.content)
        if let miniNotes = existingMiniNotes {
            sectionSyncService.syncMiniNotesBackPublic(miniNotes, projectId: projectId)
        }

        // Phase 2 (t-94369a83), §2.4: the SYNCHRONOUS half of the insertion (debounce
        // cancel, generation bump), same as the non-zoomed path -- see
        // `beginImmediateInsertion`'s own doc comment.
        let insertionGeneration = footnoteSyncService.beginImmediateInsertion()

        // Push to editor via normal content path, then push block IDs for body only. Registered so the
        // lifecycle save sequence's step 3 awaits it, as it does the three database-rebuild handlers' Tasks.
        let rebuildTask: Task<Void, Never> = Task {
            // Create definition in DB (reuses existing logic). E4: capture the inserted
            // row's id for the `.scrollToFootnoteDefinition` post below, same as the
            // non-zoomed path in ContentView+FootnoteHandlers.swift. NOTE: in zoom
            // mode the mini-Notes tail is NOT included in `pushBlockIds`'s array
            // (isNotes blocks are excluded -- see the KNOWN RESIDUAL RISK comment on
            // the `pushBlockIds` call below), so this id will typically be absent from
            // the JS side's `getAllBlockIds()` map when zoomed; Milkdown's
            // `focusFootnoteDefinition` falls back to its node/text search in that case
            // (loudly logged), same as any other blockId-miss.
            let insertedBlockId = await footnoteSyncService.commitImmediateInsertion(
                label: label, projectId: projectId, generation: insertionGeneration)

            // Re-check zoom/project haven't changed while the commit was in flight.
            guard editorState.zoomedSectionId == zoomedSectionIdAtStart,
                  documentManager.projectId == projectId else {
                DebugLog.log(.footnotes, "[ContentView] handleZoomedFootnoteInsertion: aborting -- " +
                    "zoom or project changed during commit (label=\(label))")
                return
            }

            // Set content state -- no further pushes accepted from here.
            editorState.contentState = .bibliographyUpdate

            // Read the FRESH, post-commit content rather than the pre-wait
            // `editorState.content` (which the commit above may have raced against
            // further typing) -- reuses the same bounded-timeout WebView-fetch
            // fallback pattern the close path (`ContentView+ProjectLifecycle.swift`'s
            // `handleProjectClosed`) already uses.
            // Feedback round 4b (t-d75f855f, follow-up ruling): a recorded, zoomed whole-write read, so the range can be written from it
            // and the push below can re-tag against it (EditorViewState+ZoomedFootnoteSave.swift).
            let freshRead = await editorState.zoomedFootnoteRead(blockSyncService)
            // UI-test seam (feedback round 4b, e2e E3): a hold between the read and the push, where only the push's re-tag can save what
            // is typed. A no-op in every normal launch.
            await TestMode.holdLiveSaveBetweenReadAndWrite(caller: "zoomed footnote insert")
            let fresh = freshRead.text
            // Round 4c (fix B): in Rich Text nothing from the read is assigned to Swift's copy (it made `updateNSView` replace the whole
            // page with older text after the push); Markdown keeps its path.
            let richText = editorState.editorMode == .wysiwyg
            if !richText {
                editorState.content = fresh
                editorState.noteSwiftCopyReplaced()   // round 3: Swift's copy replaced; the footnote service forgets its posted renumber
            }

            // Recalculate zoom range using count-based boundary, from `fresh` (passed explicitly: in Rich Text it is not `content`), so
            // this and everything below is built from `fresh` -- never from pre-wait state.
            recalculateZoomRangeCountBased(projectId: projectId, text: fresh)

            // Rebuild zoomed content with updated mini #Notes
            let (body, _) = SectionSyncService.stripZoomNotes(from: fresh)
            let refs = FootnoteSyncService.extractFootnoteRefs(from: body)

            // Get ALL definitions from DB
            let notesMd = footnoteSyncService.buildNotesSectionMarkdown(projectId: projectId) ?? ""
            let allDefs = FootnoteSyncService.extractFootnoteDefinitions(from: notesMd)

            var miniNotesSection = "\n\n<!-- ::zoom-notes:: -->\n# Notes\n"
            for ref in refs {
                let def = allDefs[ref] ?? ""
                miniNotesSection += "\n[^\(ref)]: \(def)\n"
            }

            if !richText {
                editorState.content = body + miniNotesSection
                editorState.noteSwiftCopyReplaced()   // round 3: Swift's copy replaced; the footnote service forgets its posted renumber
            }
            // Set pending image meta for CodeMirror (footnote insertion doesn't change figures)
            if let result = fetchBlocksWithIds() {
                editorState.pendingImageMeta = result.imageMeta
            }
            // DERIVED REFRESH (default, genuinely ambiguous -- flagged): a deliberate user
            // action (footnote insertion) synthesizes new content, arguably closer to an
            // intentional replacement, but this path is NOT a mode/zoom/project transition and
            // can plausibly land while the user keeps typing elsewhere in the zoomed body.
            // Left DERIVED so the settle-window guard can defer-and-retry rather than risk
            // taking a concurrent edit's undo history with it.
            updateSourceContentIfNeeded()

            // Round 4c (fix B): Rich Text writes the body from the read, pushes the ids with the re-tag, then replaces only the page's
            // mini-Notes tail and takes the page's text into Swift's copy (EditorViewState+ZoomedFootnoteSave.swift).
            if richText {
                await editorState.finishZoomedFootnoteInsertionRichText(
                    blockSyncService, read: freshRead, miniNotes: miniNotesSection, projectId: projectId
                ) {
                    await Task.yield()
                    postScrollToFootnoteDefinition(label: label, blockId: insertedBlockId)
                }
                return
            }

            guard editorState.zoomedBlockRange != nil else {
                editorState.contentState = .idle
                return
            }

            // Push block IDs for body blocks in zoom range
            // KNOWN RESIDUAL RISK (single-source-splice plan, Part 2): pushBlockIds applies
            // a DB-derived ID array positionally onto a doc built from an independently-
            // serialized body string. Footnote-definition (isNotes) blocks are excluded from
            // this array, so the footnote-blanking vector cannot occur here; a body-paragraph
            // mis-ID is theoretically possible but unobserved. Not fixed this pass to keep the
            // change surgical.
            // Feedback round 4b (t-d75f855f, follow-up ruling): Markdown mode keeps the round-4b path (the Rich Text page is not on
            // screen, so the read is Swift's copy and nothing is written from it).
            await editorState.saveZoomedFootnoteBodyAndPushIds(blockSyncService, read: freshRead, projectId: projectId)

            editorState.contentState = .idle

            await Task.yield()

            postScrollToFootnoteDefinition(label: label, blockId: insertedBlockId)
        }
        editorState.registerRebuildTask(rebuildTask)
    }

    /// Scroll to the new definition (both modes, at the end of the zoomed insertion).
    private func postScrollToFootnoteDefinition(label: String, blockId: String?) {
        var scrollUserInfo: [String: Any] = ["label": label]
        if let blockId {
            scrollUserInfo["blockId"] = blockId
        }
        NotificationCenter.default.post(
            name: .scrollToFootnoteDefinition,
            object: nil,
            userInfo: scrollUserInfo
        )
    }

    private func recalculateZoomRangeCountBased(projectId: String, text: String) {
        guard let db = documentManager.projectDatabase,
              let zoomedId = editorState.zoomedSectionId,
              let headingBlock = try? db.fetchBlock(id: zoomedId) else { return }

        let headingStart = headingBlock.sortOrder

        // Count body blocks in zoom scope (same approach as flushContentToDatabase)
        let (body, _) = SectionSyncService.stripZoomNotes(from: text)
        // C5: threads the DB-resolved Notes title for consistency with every other production
        // `BlockParser.parse` site -- low-stakes here specifically (only `bodyBlocks.count` is
        // used, and `body` is already mini-Notes-stripped so Notes recognition rarely matters),
        // but `db`/`projectId` are already in scope so there is no reason to leave it defaulted.
        let bodyBlocks = BlockParser.parse(
            markdown: body,
            projectId: projectId,
            notesHeaderName: try? db.fetchNotesHeadingTitle(projectId: projectId)
        )
        let allBlocks = (try? db.fetchBlocks(projectId: projectId)) ?? []
        // t-ef12ff75: the start is the zoomed heading's number, or lower when a block was put above the heading while zoomed (a zoomed
        // front insert: `widenZoomedBlockRange`). Resetting it to the heading's would drop that block from the next refilter.
        let newStart = editorState.zoomRangeStart(headingSortOrder: headingStart, allBlocks: allBlocks)
        // The body count includes the blocks above the heading, which sit BELOW `headingStart`: the end is that many rows nearer, or it
        // would overshoot into the next section by as many rows.
        let rowsAboveHeading = allBlocks.filter { $0.sortOrder >= newStart && $0.sortOrder < headingStart }.count
        let newEnd = headingStart + Double(bodyBlocks.count - rowsAboveHeading)
        let blockAtEnd = allBlocks.first { $0.sortOrder >= newEnd }

        editorState.zoomedBlockRange = (start: newStart, end: blockAtEnd?.sortOrder)
    }
}
