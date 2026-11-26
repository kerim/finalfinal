// Annotation types matching Milkdown
export type AnnotationType = 'task' | 'comment' | 'reference';

export interface ParsedAnnotation {
  type: AnnotationType;
  text: string;
  offset: number;
  completed?: boolean; // Match Milkdown API naming
}

// Find/replace options and result types
export interface FindOptions {
  caseSensitive?: boolean;
  wholeWord?: boolean;
  regexp?: boolean;
}

export interface FindResult {
  matchCount: number;
  currentIndex: number;
}

export interface SearchState {
  query: string;
  matchCount: number;
  currentIndex: number;
  options: FindOptions;
}

declare global {
  interface Window {
    FinalFinal: {
      setContent: (markdown: string, options?: { scrollToStart?: boolean }) => void;
      getContent: () => string;
      getContentClean: () => string; // Content with anchors stripped
      getContentRaw: () => string; // Content including hidden anchors
      setFocusMode: (enabled: boolean) => void;
      /** Typewriter scrolling. Swift sends `focusMode && typewriterScrollingEnabled`;
       *  `lineOffset` is whole lines, clamped to [-10, 10] on both sides. */
      setTypewriterConfig: (config: { enabled: boolean; lineOffset: number }) => void;
      getStats: () => { words: number; characters: number };
      getCurrentSectionTitle: () => string | null;
      scrollToOffset: (offset: number) => void;
      setTheme: (cssVariables: string) => void;
      getCursorPosition: () => {
        line: number;
        column: number;
        scrollFraction: number;
        cursorIsVisible: boolean /** Floating-point markdown line at viewport top. 6.6 = 60% through line 6 */;
        topLine: number;
      };
      setCursorPosition: (pos: { line: number; column: number }) => void;
      scrollCursorToCenter: () => void;
      scrollToFraction: (fraction: number) => void;
      scrollToLine: (line: number) => void;
      insertAtCursor: (text: string) => void;
      insertBreak: () => void;
      focus: () => void;
      // Batch initialization for faster startup
      initialize: (options: {
        content: string;
        theme: string;
        cursorPosition: { line: number; column: number } | null;
      }) => void;
      // Annotation API
      setAnnotationDisplayModes: (modes: Record<string, string>) => void;
      getAnnotations: () => ParsedAnnotation[];
      scrollToAnnotation: (index: number) => void;
      insertAnnotation: (type: string) => void;
      /** Deletes the inline annotation at `index` (same ordering as getAnnotations()),
       * verified against `expectedType`/`expectedText` before acting (falls back to a unique
       * type+text re-scan, refusing on a stale index with zero or multiple matches -- see
       * api.ts's doc comment). A normal user transaction, so source mode's own text-undo
       * history undoes it. */
      deleteInlineAnnotation: (index: number, expectedType: string, expectedText: string) => boolean;
      // Highlight API
      toggleHighlight: () => boolean;
      // Formatting API
      toggleBold: () => boolean;
      toggleItalic: () => boolean;
      toggleStrikethrough: () => boolean;
      setHeading: (level: number) => boolean;
      toggleBulletList: () => boolean;
      toggleNumberList: () => boolean;
      toggleBlockquote: () => boolean;
      toggleCodeBlock: () => boolean;
      toggleInlineCode: () => boolean;
      insertLink: () => boolean;
      // Citation API (CAYW picker callbacks)
      // data.requestId (and the requestId passed to cancelled/error) is an opaque
      // round-trip token identifying which pending /cite request this resolves — NOT a
      // document position. The original command position can go stale during the async
      // Zotero round-trip, so editor-state.ts tracks it separately (remapped across
      // edits by cayw-remap-plugin.ts); this id is only used to look up that entry.
      citationPickerCallback: (data: any, items: any[]) => void;
      citationPickerCancelled: (requestId: number) => void;
      citationPickerError: (message: string, requestId: number) => void;
      // Insert a brand-new citation at the current cursor (native toolbar "Cite" button)
      insertCitation: () => void;
      // Spellcheck API
      setSpellcheckResults: (
        requestId: number,
        results: Array<{
          from: number;
          to: number;
          word: string;
          type: string;
          suggestions: string[];
          message?: string | null;
          ruleId?: string | null;
          isPicky?: boolean;
        }>
      ) => void;
      enableSpellcheck: () => void;
      disableSpellcheck: () => void;
      triggerSpellcheck: () => void;
      /** Read-only: current spellcheck module-flag state (for regression tests
       *  verifying applyPersistedToggleStates re-applied a persisted preference
       *  to a fresh editor instance — see Swift-side ToggleStateRegressionTests). */
      isSpellcheckEnabled: () => boolean;
      // Smart quotes API
      enableSmartQuotes: () => void;
      disableSmartQuotes: () => void;
      /** Read-only: current smart-quotes module-flag state (same purpose as
       *  isSpellcheckEnabled above). */
      isSmartQuotesEnabled: () => boolean;
      // Footnote API
      setFootnoteDefinitions: (defs: Record<string, string>) => void;
      insertFootnote: (atPosition?: number) => string | null;
      renumberFootnotes: (mapping: Record<string, string>) => void;
      scrollToFootnoteDefinition: (label: string) => void;
      setZoomFootnoteState: (zoomed: boolean, maxLabel: number) => void;
      // Find/replace API
      find: (query: string, options?: FindOptions) => FindResult;
      findNext: () => FindResult | null;
      findPrevious: () => FindResult | null;
      replaceCurrent: (replacement: string) => boolean;
      replaceAll: (replacement: string) => number;
      clearSearch: () => void;
      getSearchState: () => SearchState | null;
      // Image API
      insertImage: (opts: { src: string; alt?: string; caption?: string }) => void;
      setImageMeta: (meta: Array<{ src: string; width?: number | null }>) => void;
      // Table API
      insertTable: (rows: number, cols: number) => void;
      formatTable: () => void;
      // Project switch reset
      resetForProjectSwitch: () => void;
      // Unified-undo API (docs/architecture/unified-undo.md). See undo-coordinator.ts for
      // the full routing design. setUndoDescriptor is pushed by
      // StructuralUndoController.pushDescriptor() after every recorded op, undo, and redo --
      // NOT after a barrier, which instead resets JS-local descriptor state via
      // clearStructuralUndoRegistry() below. receiveUndoOutcome/receiveRedoOutcome are Swift's
      // one-shot reply to a JS-initiated structuralUndoRequested/structuralRedoRequested.
      requestUnifiedUndo: () => void;
      requestUnifiedRedo: () => void;
      setUndoDescriptor: (descriptor: { undoTopOpId?: string; redoTopOpId?: string }) => void;
      receiveUndoOutcome: (opId: string, outcome: 'performed' | 'fallback' | 'failed' | 'cancelled') => void;
      receiveRedoOutcome: (opId: string, outcome: 'performed' | 'fallback' | 'failed' | 'cancelled') => void;
      // Structural op lifecycle (Phase 3, plan §4.4) -- called by StructuralUndoController.swift.
      beginStructuralOp: (opId: string) => boolean;
      finalizeStructuralOpPostOpDoc: (opId: string) => boolean;
      // N1 (Phase B remediation plan): cancels pending CAYW/image-drop insertions at every
      // structural op/undo/redo boundary -- see api.ts's doc comment.
      cancelPendingInsertions: () => void;
      // N4 (Phase B remediation plan): force-closes editing popups, clears find/replace
      // state, invalidates the scroll-map cache at the same boundaries.
      closeEditingPopupsAndClearBoundaryState: () => void;
      // N6 (Phase B remediation plan): removes just the ONE mid-sequence op's own
      // not-yet-finalized registry entry after a forward-op failure -- unlike
      // clearStructuralUndoState (eviction), does NOT clear editor text-undo history.
      clearFailedStructuralOpEntry: (opId: string) => void;
      // Barrier/eviction JS-side clears (Phase 5, plan §4.1/§4.5/§5 backlog).
      // `keep` (optional): a user zoom-out's carry, the ids of the entries that survive the clear (see undo-coordinator.ts).
      clearStructuralUndoRegistry: (keep?: readonly string[]) => void;
      // MF-1 (Phase 5 review round): scoped to one evicted opId, not a whole-registry clear.
      clearStructuralUndoState: (opId: string) => void;
      // Editor-first structural commands in Markdown mode (t-4a8fd8af). The JSON contract is documented at the top of
      // api-structural-markdown.ts; Swift reads each result as JSON.stringify(...).
      markdownStructuralEditorFirst: (
        request: string | object
      ) => import('./api-structural-markdown').MarkdownStructuralResult;
      markdownStructuralSwap: (
        opId: string,
        direction: 'undo' | 'redo',
        requestJson?: string | object
      ) => import('./api-structural-markdown').MarkdownStructuralResult;
      // The sidebar drag-reorder of a section, editor-first (Phase 4b, Markdown slice 2). The JSON contract is documented at the top of
      // api-structural-markdown-reorder.ts; Swift reads the result as JSON.stringify(...).
      markdownStructuralReorder: (
        request: string | object
      ) => import('./api-structural-markdown-reorder').MarkdownReorderResult;
      // Duplicate Section, editor-first (Phase 4b, Markdown slice 3). The JSON contract is documented at the top of
      // api-structural-markdown-duplicate.ts; Swift reads the result as JSON.stringify(...).
      markdownStructuralDuplicate: (
        request: string | object
      ) => import('./api-structural-markdown-duplicate').MarkdownDuplicateResult;
      // The three Version History restores (Restore Entire Project, Replace Current Section, Insert as New Section), editor-first (Phase 4b,
      // Markdown slice 4). The JSON contract is documented at the top of api-structural-markdown-restore.ts; Swift reads the result as
      // JSON.stringify(...).
      markdownStructuralRestore: (
        request: string | object
      ) => import('./api-structural-markdown-restore').MarkdownRestoreResult;
      // B5 (t-4a8fd8af): while non-null, renumberFootnotes is applied outside the text history (a structural settle's renumber).
      // SET: setStructuralSettleOpId(opId, notesHeadingLine?). `notesHeadingLine` is the Notes heading's line as Swift's rows have it
      // ("## Notes"); when given, the settle's renumber also sorts the Notes definitions in the same transaction (notes-region-sort.ts).
      // CLEAR: setStructuralSettleOpId(null, expecting?). With `expecting` given, clears ONLY if the current value === expecting
      // (compare-and-clear, so an earlier settle's clear cannot drop a later, overlapping settle's flag); null without `expecting`
      // clears unconditionally. A clear also forgets the heading line.
      setStructuralSettleOpId: (opId: string | null, secondArgument?: string | null) => void;
      // O28 (t-4a8fd8af): replaces only the Notes or bibliography region, if it still holds `expectedOld`. JSON contract: api-managed-region.ts.
      markdownReplaceManagedRegion: (
        request: string | object
      ) => import('./api-managed-region').MarkdownManagedRegionResult;
      // O19 (t-4a8fd8af): presses held behind the in-flight structural request.
      heldUndoPressCount: () => number;
      // Phase 5 job A8 (api-transition.ts): the zoom transition. `beginTransition` returns the live raw text and starts holding and
      // recording in one turn; `swapTransition` replaces the text with the target and puts the recorded typing back on top in one turn
      // (typing outside a zoomed chapter comes back as `outside`), or refuses with the live text as `raw`; `endTransition` ends a hold
      // whose swap never came (`null`: any hold).
      beginTransition: () => import('./api-transition').MarkdownTransitionBeginResult;
      swapTransition: (
        token: number,
        options: import('./api-transition').MarkdownSwapOptions
      ) => import('./api-transition').MarkdownSwapResult;
      endTransition: (token: number | null, mode?: 'send' | 'discard') => { ended: boolean };
      // Phase 5 job A10 (api-transition.ts): the Markdown -> Rich Text switch reads the held page's live text without ending the hold.
      takeTransitionText: (token: number) => import('./api-transition').MarkdownTransitionTakeResult;
      // Phase 5 job A9 (api-switch.ts): the incoming Markdown page of a Rich Text -> Markdown switch (tracking, the carry, the end).
      prepareIncomingSwitch: () => { ok: boolean; chars: number };
      applySwitchCarry: (
        options: import('./api-switch').SwitchCarryOptions
      ) => import('./api-switch').SwitchCarryResult;
      finishIncomingSwitch: (mode?: 'send' | 'discard') => { ended: boolean };
      // Combined poll data
      getPollData: () => string;
      // Test snapshot hook
      __testSnapshot: () => any;
    };
  }
}
