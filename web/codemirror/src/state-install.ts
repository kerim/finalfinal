// The leaf the structural-undo modules share: how a wholesale EditorState is installed on the live view, the pieces of the old state a
// swap carries across, the diagnostic `trace`, and `clearHistory`. It sits BELOW api.ts, api-structural-markdown*.ts, undo-coordinator.ts
// and notes-region-sort.ts and imports none of them, so those files can all import it without closing a loop (the old home of these
// functions, api-structural-markdown.ts, imported undo-coordinator.ts, which imported api.ts, which imported it back).
// __tests__/import-cycles.test.ts fails if a file in this folder is ever part of an import loop again.

import { getSearchQuery, type SearchQuery, setSearchQuery } from '@codemirror/search';
import { EditorState } from '@codemirror/state';
import { EditorView } from '@codemirror/view';
import { describeError } from '../../shared/log-safe';
import { getEditorExtensions, getEditorView } from './editor-state';
import { readImageMeta, setImageMeta } from './image-preview-plugin';
import { installLineHeightFix } from './line-height-fix';
import { clearRecentUserEditSpan } from './recent-edit-span';
import { resetSpellcheckAfterStateSwap } from './spellcheck-plugin';

// === Diagnostics ===

/** A diagnostic must never break the operation it observes. Counts, ids and timings only, never document text. */
export function trace(message: string): void {
  try {
    (window as any).webkit?.messageHandlers?.errorHandler?.postMessage({
      type: 'debug',
      message: `[STRUCT-TRACE] ${message}`,
    });
  } catch {
    // Swallowed on purpose: see the comment above.
  }
}

// === Installing a state ===

/** A carried-over piece of the live state that a wholesale state swap would otherwise lose, and how to put it back (O5). */
interface CarriedState {
  name: string;
  /** Read from the LIVE state, before the swap. */
  capture(state: EditorState): unknown;
  /** Put back on the swapped-in view. */
  reapply(view: EditorView, captured: unknown): void;
}

/**
 * Everything the swap must re-apply. There are no CodeMirror Compartments in this editor's extension set (the plan assumed some):
 * the settings live either in module state, which a state swap does not touch, or in a StateField, which the swapped-in state
 * brings back at the VALUE it had when the checkpoint was taken. What really needs help:
 *   * the image widths (a StateField, pushed by Swift as images are resized after the checkpoint);
 *   * the spellcheck results (module state, but their positions belong to the document just replaced);
 *   * the line-height patch (installed on the view's DocView, which `setState` replaces);
 *   * the search query (a library StateField that the new state initialises empty, while api.ts keeps its own module copy of the query:
 *     without this, Find Next / Find Previous after an install would find nothing).
 */
const CARRIED_STATE: CarriedState[] = [
  // First: it patches the view's NEW DocView, which every dispatch below measures with.
  { name: 'lineHeightFix', capture: () => null, reapply: (view) => installLineHeightFix(view) },
  {
    name: 'imageMeta',
    capture: (state) => readImageMeta(state),
    reapply: (_view, captured) => setImageMeta(captured as Array<{ src: string; width: number }>),
  },
  { name: 'spellcheck', capture: () => null, reapply: () => resetSpellcheckAfterStateSwap() },
  // The span the user last typed in was never remapped through the swap (a swap has no transaction): left alone, a Swift-derived
  // `setContent` landing in the next 2.5 s can be classed as overlapping the typing and become its own undo step (L-1).
  { name: 'recentEditSpan', capture: () => null, reapply: () => clearRecentUserEditSpan() },
  {
    name: 'searchQuery',
    capture: (state) => getSearchQuery(state),
    reapply: (view, captured) => {
      const query = captured as SearchQuery;
      if (query.search !== '') view.dispatch({ effects: setSearchQuery.of(query) });
    },
  },
];

export interface InstallOptions {
  /** Which caller installs: 'swap' | 'put-back' | 'renumber-keep' | 'drag-trim' | 'delete-trim' | 'restore-trim'. Only for the trace. */
  label: string;
  /** Keep the scroll position instead of scrolling the caret into view. For installs that keep the document. */
  keepScroll?: boolean;
}

/**
 * Puts `state` on the view in place of the current one, the way every swap here does: the wholesale `setState` (CodeMirror refuses it
 * during an update, and it throws before it changes anything), then the carried pieces of the old state that a swap would lose
 * (`CARRIED_STATE`), then the scroll. From the `setState` on nothing below may turn the swap into a failure.
 *
 * Every state install is EVERYDAY with benign effects: the height map is re-estimated, spellcheck underlines are reset and re-requested,
 * the status bar's selection count and the floating toolbar are cleared until the next selection change, and the typewriter reserve is
 * rebuilt. Callers (named in the trace by `label`): the structural undo ('swap'), the redo's put-back ('put-back'), the footnote renumber
 * that keeps a waiting redo list (api.ts, 'renumber-keep'), and the three clicks that first trim the redo list, the reorder
 * ('drag-trim', api-structural-markdown-reorder.ts), the Delete ('delete-trim') and the restore ('restore-trim',
 * api-structural-markdown-restore.ts).
 *
 * The scroll. The swaps bring back another document (or the checkpoint's view of it), so they scroll the caret into view ('nearest').
 * An install that KEEPS the document (`keepScroll`: the put-back, the renumber-keep, the two trims) must not move the page: it takes
 * `scrollSnapshot()` before the `setState` (which rebuilds the DocView and loses the scroll position) and dispatches it afterwards. The
 * renumber-keep is triggered by Swift's timer, not by the user, who may have scrolled away to look at the copy.
 *
 * Measured in the real app (VM, books of six and twelve chapters; a user who had scrolled away from the caret presses Cmd-Shift-Z to redo
 * a Duplicate): with the put-back install the page ends about 130 pt (about 6 lines) from where it was, and stays there; without the
 * put-back the structural redo alone moves the page off the screen, because the redo restores the selection and CodeMirror scrolls it
 * into view. So the install already keeps the page much closer than the redo does. Two attempts to remove the remaining 130 pt were
 * measured and dropped: a correction that puts a reference line a third of the way down the page back where it was made it worse (the
 * lines between the reference and the text being read keep changing height after the install), and parsing the new state up to the end
 * of the old viewport before the install changed nothing. An install with nothing else moving (the renumber-keep, triggered by Swift's
 * timer) has not been measured in the real app: the renumber is too rarely on time for the test to meet it.
 */
export function installState(view: EditorView, state: EditorState, options: InstallOptions): void {
  const { label, keepScroll = false } = options;
  const captured = CARRIED_STATE.map((item) => ({ item, value: item.capture(view.state) }));
  let scroll: ReturnType<EditorView['scrollSnapshot']> | null = null;
  if (keepScroll) {
    try {
      scroll = view.scrollSnapshot();
    } catch (error) {
      trace(`markdown-install[${label}] scroll snapshot threw: ${describeError(error)}`);
    }
  }

  // The only step that can throw, and it throws before it changes anything (CodeMirror refuses a swap during an update).
  view.setState(state);

  for (const { item, value } of captured) {
    try {
      item.reapply(view, value);
    } catch (error) {
      trace(`markdown-install[${label}] re-apply ${item.name} threw: ${describeError(error)}`);
    }
  }
  try {
    view.dispatch({
      effects: scroll ?? EditorView.scrollIntoView(view.state.selection.main.head, { y: 'nearest', yMargin: 50 }),
    });
  } catch (error) {
    trace(`markdown-install[${label}] scroll threw: ${describeError(error)}`);
  }
}

// === Clearing the undo history ===

/**
 * Clear the CodeMirror undo/redo history stack after a structural, DB-driven document rebuild
 * (sidebar section delete/duplicate/undo). Mirrors Milkdown's `clearEditorHistory()` in
 * api-content.ts for the same reason: setContent()'s own push deliberately dispatches with
 * `addToHistory: false`, but prior undo-history entries anchored inside the section that just
 * changed are still sitting on the stack -- undoing back through them (Cmd-Z) could resurrect
 * text the DB no longer has a matching Block row for.
 *
 * This function does NOT use Milkdown's scoped double-reconfigure technique, but that's a
 * choice, not a hard constraint: a `Compartment`-wrapped `history()` extension WOULD allow the
 * same kind of scoped swap (and would need the identical two-step remove-then-re-add dance,
 * since `@codemirror/commands`'s history field is module-level singleton state too, just like
 * prosemirror-history's) -- this codebase's `history()` just isn't wrapped in one today.
 * Rebuilding a fresh `EditorState` (the same technique `resetForProjectSwitch()` (api.ts) already
 * uses to get a guaranteed-empty history) is the simpler route absent that compartment.
 *
 * This preserves the CURRENT doc and the text selection (both are threaded into the new
 * `EditorState` explicitly) -- unlike `resetForProjectSwitch()`, which deliberately starts from
 * a blank doc. It is NOT otherwise a scoped, undo-stack-only clear: `EditorView.setState()`
 * destroys and recreates every ViewPlugin (image previews, spellcheck decorations, etc.) and
 * does not preserve scroll position, exactly like `resetForProjectSwitch()` (api.ts) does -- the
 * only things this function actually spares that a full project-wide reset wouldn't are the
 * document content and the caret/selection offset.
 */
export function clearHistory(): void {
  const view = getEditorView();
  if (!view) return;

  const newState = EditorState.create({
    doc: view.state.doc,
    selection: view.state.selection,
    extensions: getEditorExtensions(),
  });
  view.setState(newState);
  installLineHeightFix(view);
}
