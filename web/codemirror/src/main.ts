/// <reference types="../global" />

import { defaultKeymap, history, redo, undo } from '@codemirror/commands';
import { markdown, markdownLanguage } from '@codemirror/lang-markdown';
import { syntaxTree } from '@codemirror/language';
import { languages } from '@codemirror/language-data';
import { search } from '@codemirror/search';
import { EditorState, type Extension } from '@codemirror/state';
import { EditorView, keymap } from '@codemirror/view';
import { installEscapeLadder, registerWebPopupOpenCheck, setTestEscapeReportDelayMs } from '../../shared/escape-ladder';
import { describeError } from '../../shared/log-safe';
import { dismissMenu as dismissSpellcheckMenu, isMenuOpen as isSpellcheckMenuOpen } from '../../shared/spellcheck-menu';
import {
  dismissPopover as dismissSpellcheckPopover,
  isPopoverOpen as isSpellcheckPopoverOpen,
} from '../../shared/spellcheck-popover';
import {
  getTypewriterTestState,
  setTypewriterEnabled,
  setTypewriterLineOffset,
} from '../../shared/typewriter-scrolling';
import { anchorPlugin } from './anchor-plugin';
import { annotationDecorationPlugin } from './annotation-decoration-plugin';
import {
  apiFindNext,
  apiFindPrevious,
  apiGetSearchState,
  apiReplaceAll,
  cancelPendingInsertions,
  citationPickerCallback,
  citationPickerCancelled,
  citationPickerError,
  clearSearch,
  closeEditingPopupsAndClearBoundaryState,
  deleteInlineAnnotation,
  find,
  focusEditor,
  formatTable,
  getAnnotations,
  getContent,
  getContentClean,
  getContentRaw,
  getCurrentSectionTitle,
  getCursorPosition,
  getStats,
  initialize,
  insertAnnotation,
  insertAtCursor,
  insertBreak,
  insertCitationAtCursor,
  insertEquation,
  insertEquationDialog,
  insertFootnote,
  insertImage,
  insertLink,
  insertTable,
  renumberFootnotes,
  replaceCurrent,
  resetForProjectSwitch,
  scrollCursorToCenter,
  scrollToAnnotation,
  scrollToFootnoteDefinition,
  scrollToFraction,
  scrollToLine,
  scrollToOffset,
  setAnnotationDisplayModes,
  setContent,
  setCursorPosition,
  setFocusMode,
  setPendingCMDropPos,
  setStructuralSettleOpId,
  setTheme,
  toggleHighlight,
} from './api';
import {
  insertLinkAtCursor,
  setHeading,
  toggleBlockquote,
  toggleBold,
  toggleBulletList,
  toggleCodeBlock,
  toggleInlineCode,
  toggleItalic,
  toggleNumberList,
  toggleStrikethrough,
} from './api-formatting';
import { markdownReplaceManagedRegion } from './api-managed-region';
import { markdownStructuralEditorFirst, markdownStructuralSwap } from './api-structural-markdown';
import { markdownStructuralDuplicate } from './api-structural-markdown-duplicate';
import { markdownStructuralReorder } from './api-structural-markdown-reorder';
import { markdownStructuralRestore } from './api-structural-markdown-restore';
import { applySwitchCarry, finishIncomingSwitch, noteSwitchTransaction, prepareIncomingSwitch } from './api-switch';
import {
  beginTransition,
  endTransition,
  noteTransitionTransaction,
  swapTransition,
  takeTransitionText,
} from './api-transition';
import { caywRemapPlugin } from './cayw-remap-plugin';
import { updateCitationAddButton } from './citations';
import {
  getEditorView,
  isPendingSlashUndoFresh,
  setEditorExtensions,
  setEditorView,
  setPendingSlashUndo,
  setZoomFootnoteState,
} from './editor-state';
import { focusModePlugin, isFocusModeEnabled } from './focus-mode-plugin';
import { footnoteDecorationPlugin } from './footnote-decoration-plugin';
import { customHighlightStyle, headingDecorationPlugin, syntaxHighlighting } from './heading-plugin';
import { cancelImageCaptionEditFromLadder, isImageCaptionPopupOpen } from './image-caption-popup';
import { imagePreviewPlugin, setImageMeta } from './image-preview-plugin';
import { installLineHeightFix } from './line-height-fix';
import { noteTransactionForEditSpanTracking } from './recent-edit-span';
import { scrollStabilizer } from './scroll-stabilizer';
import { selectionStatsPlugin } from './selection-stats-plugin';
import { selectionToolbarPlugin } from './selection-toolbar-plugin';
import { dismissSlashMenu, isSlashMenuOpen, slashMenuPlugin } from './slash-completions';
import {
  disableSmartQuotes,
  enableSmartQuotes,
  handleBeforeInput,
  isSmartQuotesEnabled,
  smartQuotesInputHandler,
} from './smart-quotes-plugin';
import {
  disableSpellcheck,
  enableSpellcheck,
  isSpellcheckEnabled,
  setSpellcheckResults,
  spellcheckPlugin,
  triggerSpellcheck,
} from './spellcheck-plugin';
import { handleTablePaste } from './table-paste';
import { typewriterExtension } from './typewriter-plugin';
import { pushOrHoldContent } from './typing-push-hold';
import {
  beginStructuralOp,
  clearFailedStructuralOpEntry,
  clearStructuralUndoRegistry,
  clearStructuralUndoState,
  finalizeStructuralOpPostOpDoc,
  handleGlobalUndoRedoKeydown,
  heldUndoPressCount,
  maybeAdvanceRegistryOnSyncOriginTx,
  maybeNotifyHistoryEdited,
  noteTypingTransaction,
  noteUserTransaction,
  receiveRedoOutcome,
  receiveUndoOutcome,
  requestUnifiedRedo,
  requestUnifiedUndo,
  setUndoDescriptor,
} from './undo-coordinator';
import './styles.css';
// Import types.ts for declare global side-effect
import './types';

/**
 * The editor's REAL extension set, with its real update listeners (the unified-undo registry advancement, the debounced
 * `contentChanged` and `sectionChanged` posts, ...). Each call builds a fresh set with fresh listener state. `initEditor`
 * uses it for the mounted editor; tests that need the real wiring build it too (web/codemirror/src/__tests__/).
 */
export function buildExtensions(): Extension[] {
  return [
    EditorView.exceptionSink.of((e) => {
      console.error('[CM Plugin Error]', e);
      (window as any).webkit?.messageHandlers?.errorHandler?.postMessage({
        type: 'plugin-error',
        message: describeError(e),
      });
    }),
    history(),
    markdown({ base: markdownLanguage, codeLanguages: languages }),
    syntaxHighlighting(customHighlightStyle),
    headingDecorationPlugin,
    focusModePlugin,
    scrollStabilizer,
    // Search extension - headless mode (no default keybindings, controlled via Swift)
    search({ top: false }),
    slashMenuPlugin,
    // Remaps pending CAYW (/cite) requests' positions across intervening edits while
    // the async Zotero round-trip is in flight — see cayw-remap-plugin.ts.
    caywRemapPlugin,
    keymap.of([
      // Filter out Mod-/ (toggle comment) from default keymap to allow Swift to handle mode
      // toggle. Filter out Shift-Mod-k (@codemirror/commands' defaultKeymap binds this to
      // deleteLine) for the identical reason: this app's own native "Insert > Citation..." menu
      // command (EditorCommands.swift, .keyboardShortcut("k", modifiers: [.command, .shift]))
      // uses the exact same combo. CONFIRMED via a live vmtest run (2026-08-22,
      // testCitationInsertRacedAgainstStructuralOpIsCancelledNotCorrupted's positive-control
      // failure): CodeMirror's own keymap facet was winning that race every time -- the
      // diagnostic log delta showed a real document edit (`docChanged: true`, then
      // `historyEdited`/`invalidateRedoBranch`) and ZERO `.zotero`-category activity, meaning
      // deleteLine ran and consumed/prevented the event before the native menu's key equivalent
      // ever got a chance, exactly like the already-filtered Mod-/ case. No other Insert-menu
      // shortcut in this app collides with a default-keymap letter binding (confirmed: `grep`
      // for "Shift-Mod-" in the installed @codemirror/commands package returns only this entry
      // and the unrelated Shift-Mod-\\ bracket-match binding) -- this is an isolated collision,
      // not a broader pattern to keep hunting for.
      //
      // Filter out Escape too, for a different reason: @codemirror/commands' defaultKeymap
      // binds Escape to simplifySelection, which returns true (and calls preventDefault)
      // whenever there is an active selection, with no relation to any dismissible layer. Left
      // unfiltered, this defeats the Esc ladder (UX contract §6, web/shared/escape-ladder.ts):
      // Focus Mode on, text selected in Source mode, Esc collapses the selection and
      // preventDefaults, the ladder's bubble-phase document listener sees `e.defaultPrevented`
      // and reports "handled" to Swift, and Swift stands down -- Focus Mode never exits, with no
      // dismissible layer having actually closed. Filtering the binding out here restores the
      // event to being genuinely unhandled by CodeMirror, so the ladder correctly falls through
      // to `dismissTopLayer` and then to Swift's native ladder when nothing in the web layer
      // consumed the Escape.
      ...defaultKeymap.filter((k) => k.key !== 'Mod-/' && k.key !== 'Shift-Mod-k' && k.key !== 'Escape'),
      // Custom undo: after slash command, also removes the "/" trigger
      {
        key: 'Mod-z',
        run: (view) => {
          // N3 (major, Phase B remediation plan): isPendingSlashUndoFresh() (not
          // getPendingSlashUndo()) -- bounds how long a stale flag stays honorable; see
          // editor-state.ts's doc comment. This binding only ever runs AFTER the
          // capture-phase unified-undo interceptor (main.ts's document-level keydown
          // listener registered below) has already declined to route the keystroke
          // structurally -- CodeMirror's ordering was already structural-first, the
          // canonical order now also applied to Milkdown.
          if (isPendingSlashUndoFresh()) {
            // Undo the slash command insertion
            undo(view);

            // Delete the "/" that was restored
            const pos = view.state.selection.main.head;
            if (pos > 0) {
              const charBefore = view.state.sliceDoc(pos - 1, pos);
              if (charBefore === '/') {
                view.dispatch({
                  changes: { from: pos - 1, to: pos, insert: '' },
                });
              }
            }
            setPendingSlashUndo(false);
            return true;
          }
          // Normal undo. This IS the real invocation of undo() for the raw-keydown path --
          // handleUnifiedUndoKeydown (undo-coordinator.ts) never calls undo() itself on
          // fallthrough, it just returns false and lets THIS keymap binding fire when the
          // event bubbles. Logging around it adds no extra call, just captures what the
          // command actually reports (return value + doc length before/after) instead of
          // inferring it -- permanent visibility, undo-mode-switch-focus investigation
          // legacy.
          {
            const docLengthBefore = view.state.doc.length;
            const commandReturned = undo(view);
            const docLengthAfter = view.state.doc.length;
            (window as any).webkit?.messageHandlers?.errorHandler?.postMessage({
              type: 'debug',
              message:
                `[UnifiedUndo] keydown-path-invocation direction=undo ` +
                `commandReturned=${commandReturned} docLengthBefore=${docLengthBefore} ` +
                `docLengthAfter=${docLengthAfter}`,
            });
            return commandReturned;
          }
        },
      },
      // Redo bindings (Mac and Windows). Same wrap-don't-duplicate rationale as the Mod-z
      // binding above.
      {
        key: 'Mod-Shift-z',
        run: (view) => {
          const docLengthBefore = view.state.doc.length;
          const commandReturned = redo(view);
          const docLengthAfter = view.state.doc.length;
          (window as any).webkit?.messageHandlers?.errorHandler?.postMessage({
            type: 'debug',
            message:
              `[UnifiedUndo] keydown-path-invocation direction=redo ` +
              `commandReturned=${commandReturned} docLengthBefore=${docLengthBefore} ` +
              `docLengthAfter=${docLengthAfter}`,
          });
          return commandReturned;
        },
      },
      {
        key: 'Mod-y',
        run: (view) => {
          const docLengthBefore = view.state.doc.length;
          const commandReturned = redo(view);
          const docLengthAfter = view.state.doc.length;
          (window as any).webkit?.messageHandlers?.errorHandler?.postMessage({
            type: 'debug',
            message:
              `[UnifiedUndo] keydown-path-invocation direction=redo ` +
              `commandReturned=${commandReturned} docLengthBefore=${docLengthBefore} ` +
              `docLengthAfter=${docLengthAfter}`,
          });
          return commandReturned;
        },
      },
      // Cmd+B: Bold (toggle)
      {
        key: 'Mod-b',
        run: () => toggleBold(),
      },
      // Cmd+I: Italic (toggle)
      {
        key: 'Mod-i',
        run: () => toggleItalic(),
      },
      // Cmd+K: Link
      {
        key: 'Mod-k',
        run: () => {
          insertLink();
          return true;
        },
      },
    ]),
    EditorView.lineWrapping,
    EditorView.theme({
      '&': {
        height: '100%',
        fontSize: 'var(--font-size-body, 18px)',
        fontWeight: 'var(--weight-body, 400)',
        lineHeight: 'var(--line-height-body, 1.75)',
      },
      '.cm-scroller': {
        overflow: 'auto',
        fontFamily: 'var(--font-body)',
        lineHeight: 'var(--line-height-body, 1.75)',
      },
    }),
    // Reset pendingSlashUndo on any editing key, handle paste/drop for images
    EditorView.domEventHandlers({
      beforeinput(event, view) {
        return handleBeforeInput(event, view);
      },
      keydown(event, view) {
        // Reset flag on any editing key (typing, backspace, delete)
        if (event.key.length === 1 || event.key === 'Backspace' || event.key === 'Delete') {
          setPendingSlashUndo(false);
        }

        // Backtick with selected text wraps as inline code
        if (event.key === '`' && !event.metaKey && !event.ctrlKey && !event.altKey) {
          const { from, to } = view.state.selection.main;
          if (from !== to) {
            event.preventDefault();
            toggleInlineCode();
            return true;
          }
        }

        return false;
      },
      click(event, view) {
        // Cmd+click to open URLs in system browser
        if (!(event.metaKey || event.ctrlKey)) return false;
        const pos = view.posAtCoords({ x: event.clientX, y: event.clientY });
        if (!pos) return false;

        const tree = syntaxTree(view.state);
        let node = tree.resolveInner(pos);
        while (node) {
          if (node.name === 'URL' || node.name === 'Autolink') {
            const url = view.state.sliceDoc(node.from, node.to).replace(/^<|>$/g, '');
            window.webkit?.messageHandlers?.openURL?.postMessage(url);
            event.preventDefault();
            return true;
          }
          if (node.name === 'Link') {
            const urlChild = node.getChild('URL');
            if (urlChild) {
              const url = view.state.sliceDoc(urlChild.from, urlChild.to);
              window.webkit?.messageHandlers?.openURL?.postMessage(url);
              event.preventDefault();
              return true;
            }
          }
          node = node.parent;
        }
        return false;
      },
      paste(event, view) {
        // Table paste — must come before image handling
        if (handleTablePaste(event, view)) {
          event.preventDefault();
          return true;
        }

        const items = event.clipboardData?.items;
        if (!items) return false;
        for (const item of items) {
          if (item.type.startsWith('image/')) {
            event.preventDefault();
            const file = item.getAsFile();
            if (!file) return true;
            const reader = new FileReader();
            reader.onload = () => {
              const base64 = (reader.result as string).split(',')[1];
              (window as any).webkit?.messageHandlers?.pasteImage?.postMessage({
                data: base64,
                type: file.type,
                name: file.name || null,
              });
            };
            reader.readAsDataURL(file);
            return true;
          }
        }
        return false;
      },
      drop(event, view) {
        const files = event.dataTransfer?.files;
        if (!files || files.length === 0) return false;
        const imageFile = Array.from(files).find((f) => f.type.startsWith('image/'));
        if (!imageFile) return false;
        event.preventDefault();
        event.stopPropagation();

        // Capture drop position
        const pos = view.posAtCoords({ x: event.clientX, y: event.clientY });
        setPendingCMDropPos(pos ?? view.state.doc.length);

        const reader = new FileReader();
        reader.onload = () => {
          const base64 = (reader.result as string).split(',')[1];
          (window as any).webkit?.messageHandlers?.pasteImage?.postMessage({
            data: base64,
            type: imageFile.type,
            name: imageFile.name || null,
          });
        };
        reader.readAsDataURL(imageFile);
        return true;
      },
    }),
    // Update citation add button on selection changes
    EditorView.updateListener.of((update) => {
      if (update.selectionSet || update.docChanged) {
        updateCitationAddButton(update.view);
      }
    }),
    // Unified-undo §4.2/§4.6 predicates -- deliberately run on EVERY transaction in the
    // update (each one's own cheap first check short-circuits whenever there's nothing in
    // the registry/descriptor to act on -- see undo-coordinator.ts). The two are mutually
    // exclusive by construction (one requires the addToHistory annotation !== false, the
    // other requires === false), so call order between them doesn't matter.
    EditorView.updateListener.of((update) => {
      for (const tr of update.transactions) {
        maybeNotifyHistoryEdited(tr);
        // §4.6 advancement rule: absorbs sync-origin transactions (addToHistory === false)
        // that land after a structural op's postOpDoc/preOpDoc was captured.
        maybeAdvanceRegistryOnSyncOriginTx(tr);
        // Real user-transaction counter for undo-coordinator.ts's permanent
        // `[UnifiedUndo]` fallthrough log (undo-mode-switch-focus investigation legacy).
        noteUserTransaction(tr);
        // P3 (4a, undo-mode-switch-focus second timing gap): tracks the span the user
        // last actually typed in, so setContent (api.ts) can tell whether an incoming
        // derived push overlaps it.
        noteTransactionForEditSpanTracking(tr);
        // Phase 4c job 2: while a Cmd-Z / Cmd-Shift-Z press is latched or queued, every change is recorded (typing-rebase.ts) so the
        // typing done meanwhile can be put back on top of the undone document. Records nothing when no press is waiting.
        noteTypingTransaction(tr);
        // Phase 5 job A8: while a zoom transition holds, every change is recorded (api-transition.ts) so the swap can put it back on top.
        noteTransitionTransaction(tr);
        // Phase 5 job A9: on the incoming page of a switch to Markdown, every change typed here is tracked (api-switch.ts) so the carry
        // can be mapped over it.
        noteSwitchTransaction(tr);
      }
    }),
    // Debounced push-based content messaging to Swift: how the Markdown editor hands its text over (Swift saves it block by block).
    // P3 (4c, undo-mode-switch-focus second timing gap): posts an OBJECT
    // `{content, wasUndo}` instead of a bare string. `wasUndo` is sticky-OR across the
    // whole 50ms aggregating window (true if ANY transaction folded into this debounced
    // push was an undo OR redo replay -- judge-review should-fix #2: widened from
    // undo-only to match Milkdown's `isHistoryTransaction`, which covers both; a redo
    // re-applying a correction is just as much "not a real user edit" as an undo
    // reverting one), so Swift can skip re-correcting a heading the user just undid
    // instead of racing straight back over it (SectionSyncService's suppression, §4d).
    // Cleared whenever the debounced callback actually fires (whether it posts or
    // early-returns) so a stale `true` can never ride into a later, unrelated push.
    (() => {
      let cmPushTimer: ReturnType<typeof setTimeout> | null = null;
      let pendingWasUndo = false;
      return EditorView.updateListener.of((update) => {
        if (update.docChanged) {
          for (const tr of update.transactions) {
            if (tr.isUserEvent('undo') || tr.isUserEvent('redo')) pendingWasUndo = true;
          }
          if (cmPushTimer) clearTimeout(cmPushTimer);
          cmPushTimer = setTimeout(() => {
            const wasUndo = pendingWasUndo;
            pendingWasUndo = false;
            if (!getEditorView()) return;
            // Phase 4c job 2: posted now, or owed until the press that is latched has been answered (typing-push-hold.ts).
            pushOrHoldContent(wasUndo);
          }, 50);
        }
      });
    })(),
    // Debounced section change push to Swift (instant highlight on cursor move)
    (() => {
      let cmSectionTimer: ReturnType<typeof setTimeout> | null = null;
      let lastTrackedTitle: string | null = null;
      return EditorView.updateListener.of((update) => {
        if (update.selectionSet || update.docChanged) {
          if (cmSectionTimer) clearTimeout(cmSectionTimer);
          cmSectionTimer = setTimeout(() => {
            const newTitle = window.FinalFinal.getCurrentSectionTitle();
            if (newTitle !== lastTrackedTitle) {
              lastTrackedTitle = newTitle;
              (window as any).webkit?.messageHandlers?.sectionChanged?.postMessage({
                title: newTitle || '',
                blockId: null, // CodeMirror has no block IDs
              });
            }
          }, 150);
        }
      });
    })(),
    // Section anchor plugin - hides <!-- @sid:UUID --> comments and handles clipboard
    anchorPlugin(),
    // Footnote decoration plugin - clickable [^N] refs and [^N]: defs
    footnoteDecorationPlugin(),
    // Annotation decoration plugin - type-colored annotation marks
    annotationDecorationPlugin(),
    // Image preview plugin - inline preview below ![alt](media/...) lines
    ...imagePreviewPlugin(),
    // Selection toolbar - floating format bar on text selection
    selectionToolbarPlugin,
    // Push selected text to Swift for status-bar selection word count
    selectionStatsPlugin,
    // Spellcheck/grammar decorations via NSSpellChecker
    ...spellcheckPlugin(),
    // Smart quotes — live curling of straight quotes as the user types
    EditorView.inputHandler.of(smartQuotesInputHandler),
    // Typewriter scrolling — keeps the caret's line at a fixed height while typing,
    // only while Focus Mode and the setting are both on. Also contributes the
    // app-origin transaction extender that api.ts's content pushes rely on.
    ...typewriterExtension,
  ];
}

function initEditor() {
  const container = document.getElementById('editor');
  if (!container) {
    console.error('[CodeMirror] #editor container not found');
    return;
  }

  // Store extensions at module level so resetForProjectSwitch can recreate EditorState
  const extensions = buildExtensions();
  setEditorExtensions(extensions);

  const state = EditorState.create({
    doc: '',
    extensions,
  });

  const view = new EditorView({
    state,
    parent: container,
  });

  // Fix CM6's defaultLineHeight measurement — must be called after EditorView creation
  // because it patches the internal docView.measureTextSize() method
  installLineHeightFix(view);

  setEditorView(view);

  // Unified-undo capture-phase keydown interceptor (docs/architecture/unified-undo.md).
  // No merge point needed here the way Milkdown's slash-commands.ts has one -- see
  // undo-coordinator.ts's header for why. Routes to the real document-equality decision in
  // undo-coordinator.ts; when nothing structural is on top of the timeline, it falls through
  // to CodeMirror's own `Mod-z`/`Mod-Shift-z`/`Mod-y` keymap bindings (including their
  // embedded smart-slash-undo logic) untouched.
  //
  // DEFERRED (do not fix now): still no event-target check -- this fires for a Cmd-Z typed
  // anywhere in the document (a native text field, a dialog, etc.), not just inside this
  // editor. Harmless when routing falls through (nothing but the editor's own keymap reacts
  // to the untouched event) but worth scoping to editor-owned targets, since routing can now
  // genuinely go structural.
  document.addEventListener(
    'keydown',
    (e) => {
      const currentView = getEditorView();
      if (!currentView) return;
      handleGlobalUndoRedoKeydown(e, currentView);
    },
    true
  );
}

// Register window.FinalFinal API — thin delegation to api.ts implementations
window.FinalFinal = {
  setContent,
  getContent,
  getCurrentSectionTitle,
  getContentClean,
  getContentRaw,
  setFocusMode,
  // Typewriter scrolling (plan §4 bridge). Swift sends `focusMode && typewriterScrollingEnabled`
  // and the persisted whole-line offset; the shared module re-clamps the offset itself.
  setTypewriterConfig: (config: { enabled: boolean; lineOffset: number }) => {
    setTypewriterEnabled(config?.enabled === true);
    setTypewriterLineOffset(config?.lineOffset ?? 0);
  },
  getStats,
  scrollToOffset,
  setTheme,
  getCursorPosition,
  setCursorPosition,
  scrollCursorToCenter,
  scrollToFraction,
  scrollToLine,
  insertAtCursor,
  insertBreak,
  focus: focusEditor,
  initialize,
  setAnnotationDisplayModes,
  getAnnotations,
  scrollToAnnotation,
  insertAnnotation,
  deleteInlineAnnotation,
  toggleHighlight,
  citationPickerCallback,
  citationPickerCancelled,
  citationPickerError,
  // Insert a brand-new citation at the current cursor (native toolbar "Cite" button)
  insertCitation: insertCitationAtCursor,
  // Footnote API
  setFootnoteDefinitions: (_defs: Record<string, string>) => {
    // CodeMirror shows raw markdown — no popup needed, but API must exist for Swift calls
  },
  insertFootnote,
  renumberFootnotes,
  scrollToFootnoteDefinition,
  setZoomFootnoteState: (zoomed: boolean, maxLabel: number) => {
    setZoomFootnoteState(zoomed, maxLabel);
  },
  // Formatting API
  toggleBold,
  toggleItalic,
  toggleStrikethrough,
  setHeading,
  toggleBulletList,
  toggleNumberList,
  toggleBlockquote,
  toggleCodeBlock,
  toggleInlineCode,
  insertLink: insertLinkAtCursor,

  // Image API
  insertImage,
  setImageMeta,

  // Table API
  insertTable,
  formatTable,

  // Math equation API
  insertEquation,
  insertEquationDialog,

  // Spellcheck API
  setSpellcheckResults,
  enableSpellcheck,
  disableSpellcheck,
  triggerSpellcheck,
  isSpellcheckEnabled,

  // Smart quotes API
  enableSmartQuotes,
  disableSmartQuotes,
  isSmartQuotesEnabled,
  find,
  findNext: apiFindNext,
  findPrevious: apiFindPrevious,
  replaceCurrent,
  replaceAll: apiReplaceAll,
  clearSearch,
  getSearchState: apiGetSearchState,
  resetForProjectSwitch,

  // Unified-undo API (docs/architecture/unified-undo.md). requestUnifiedUndo/Redo are the
  // menu-path entry points (Edit > Undo/Redo), routing through the same document-equality
  // decision as the keyboard interceptor; when the native timeline has nothing on top, both
  // fall through to CodeMirror's own text undo/redo. setUndoDescriptor is pushed by
  // StructuralUndoController.pushDescriptor() after every recorded op, undo, and redo -- NOT
  // after a barrier, which instead resets JS-local descriptor state via
  // clearStructuralUndoRegistry() below. receiveUndoOutcome/receiveRedoOutcome are Swift's
  // one-shot reply to a JS-initiated structuralUndoRequested/structuralRedoRequested.
  requestUnifiedUndo,
  requestUnifiedRedo,
  setUndoDescriptor,
  receiveUndoOutcome,
  receiveRedoOutcome,
  // Structural op lifecycle (Phase 3) -- called by StructuralUndoController.swift: registry population for the old body's ops. The
  // Markdown undo swaps the recorded checkpoint in through markdownStructuralSwap (below) -- see undo-coordinator.ts's header.
  beginStructuralOp,
  finalizeStructuralOpPostOpDoc,
  // N1 (Phase B remediation plan): cancels pending CAYW/image-drop insertions at every
  // structural op/undo/redo boundary -- see api.ts's doc comment. Previously absent here,
  // so Swift's unconditional `window.FinalFinal.cancelPendingInsertions?.()` silently
  // no-op'd in Source mode.
  cancelPendingInsertions,
  // N4 (Phase B remediation plan): force-closes editing popups, clears find/replace state,
  // invalidates the scroll-map (heading-metrics) cache at the same boundaries.
  closeEditingPopupsAndClearBoundaryState,
  // N6 (Phase B remediation plan): removes just the ONE mid-sequence op's own
  // not-yet-finalized registry entry after a forward-op failure -- see undo-coordinator.ts's
  // doc comment for why this must NOT clear editor text-undo history the way
  // clearStructuralUndoState (eviction) does.
  clearFailedStructuralOpEntry,
  // Barrier/eviction JS-side clears (Phase 5, plan §4.1/§4.5/§5 backlog) -- called by
  // UnifiedUndoService.invalidateAll()/record()'s eviction path via ContentView's
  // clearStructuralRegistry/clearEditorHistories closures.
  clearStructuralUndoRegistry,
  clearStructuralUndoState,

  // Editor-first structural commands in Markdown mode (t-4a8fd8af) -- see api-structural-markdown.ts for the JSON contract.
  markdownStructuralEditorFirst,
  markdownStructuralSwap,
  // The sidebar drag-reorder of a section, editor-first (Phase 4b, Markdown slice 2) -- see api-structural-markdown-reorder.ts.
  markdownStructuralReorder,
  // The Duplicate Section of a section, editor-first (Phase 4b, Markdown slice 3) -- see api-structural-markdown-duplicate.ts.
  markdownStructuralDuplicate,
  // The three Version History restores, editor-first (Phase 4b, Markdown slice 4) -- see api-structural-markdown-restore.ts.
  markdownStructuralRestore,
  // The renumber flag of a structural settle (B5): while set, `renumberFootnotes` is not a text-history step.
  setStructuralSettleOpId,
  // Region-scoped replace of the Notes / bibliography text (O28): see api-managed-region.ts for the JSON contract.
  markdownReplaceManagedRegion,
  // How many Cmd-Z / Cmd-Shift-Z presses are held behind the in-flight structural request (O19); Swift reads it when a close starts.
  heldUndoPressCount,
  // Phase 5 job A8 (api-transition.ts): the zoom transition (begin: live text + hold + recording; swap: target + replay; end: a lost hold).
  beginTransition,
  swapTransition,
  endTransition,
  // Phase 5 job A10 (api-transition.ts): the switch to Rich Text reads the held page's text without ending the hold.
  takeTransitionText,
  // Phase 5 job A9 (api-switch.ts): the incoming page of a switch to Markdown.
  prepareIncomingSwitch,
  applySwitchCarry,
  finishIncomingSwitch,

  // Combined poll data for batched 3s fallback polling
  getPollData() {
    return JSON.stringify({
      stats: window.FinalFinal.getStats(),
      sectionTitle: window.FinalFinal.getCurrentSectionTitle(),
      sectionBlockId: null,
    });
  },

  // Test snapshot hook — read-only, calls existing API methods, no behavior change
  __testSnapshot() {
    const content = window.FinalFinal.getContent();
    const cursorPosition = window.FinalFinal.getCursorPosition();
    const stats = window.FinalFinal.getStats();
    const tw = getTypewriterTestState();
    return {
      content,
      cursorPosition,
      stats,
      editorReady: true,
      focusModeEnabled: isFocusModeEnabled(),
      typewriterActive: tw.active,
      typewriterReserve: tw.reserve,
      typewriterRest: tw.rest,
      typewriterTriggerCount: tw.triggerCount,
      typewriterLastReason: tw.lastReason,
    };
  },

  // Test-only hook (never called in production) -- see escape-ladder.ts's
  // `setTestEscapeReportDelayMs` doc comment.
  __testSetEscapeReportDelayMs: setTestEscapeReportDelayMs,
};

// Initialize on DOM ready
if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', initEditor);
} else {
  initEditor();
}

/**
 * CodeMirror's ordered "close the innermost open thing" check for the Esc ladder (UX contract
 * §6). The image caption popup is defense-in-depth (its own input keydown handler already
 * dismisses itself via preventDefault + cancel, honored upstream through `e.defaultPrevented`
 * -- see web/shared/escape-ladder.ts's top-of-file doc comment). The slash menu genuinely
 * needs to be checked here: its old Escape handling lived in a document-level CAPTURE listener
 * that called stopPropagation(), which would otherwise stop this bubble-phase listener from
 * seeing the event at all (see slash-completions.ts).
 */
function codeMirrorDismissTopLayer(): boolean {
  if (isSlashMenuOpen()) {
    dismissSlashMenu();
    return true;
  }
  if (isImageCaptionPopupOpen()) {
    cancelImageCaptionEditFromLadder();
    return true;
  }
  if (isSpellcheckMenuOpen()) {
    dismissSpellcheckMenu();
    return true;
  }
  if (isSpellcheckPopoverOpen()) {
    dismissSpellcheckPopover();
    return true;
  }
  return false;
}

/**
 * CodeMirror's aggregate "is ANY web-owned popup/menu open" check for the new `webPopupOpen`
 * signal (t-784ff3aa fix round) -- the exact same OR of predicates `codeMirrorDismissTopLayer`
 * above checks, minus the dismiss side effects. Registered with the shared escape-ladder
 * module -- see Milkdown's `isAnyWebPopupOpen`/escape-ladder.ts's own doc comment for why.
 */
function isAnyWebPopupOpen(): boolean {
  return isSlashMenuOpen() || isImageCaptionPopupOpen() || isSpellcheckMenuOpen() || isSpellcheckPopoverOpen();
}

// Esc ladder (UX contract §6) -- one bubble-phase `document` listener owns Escape dismissal
// for this editor. Not tied to editor readiness: it only adds a document-level listener, and
// each dismiss-check above already guards on its own popup/menu being open.
installEscapeLadder(codeMirrorDismissTopLayer);
registerWebPopupOpenCheck(isAnyWebPopupOpen);
