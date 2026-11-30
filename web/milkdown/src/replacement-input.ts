// Rich Text handling of macOS text replacements: autocorrect, the spelling menu, a pick from the completion list and inline
// word prediction, all of which WebKit delivers as a `beforeinput` of type `insertReplacementText` (t-717a0bc5).
//
// WebKit's own default for these edits the DOM behind ProseMirror's back, so every one is cancelled and, where it should
// happen, carried out as a ProseMirror transaction instead. Three rules:
//
// 1. An inline prediction stays out of the document. When the user pauses mid-word, macOS shows the rest of a predicted
//    word in gray and WebKit sends an `insertReplacementText` swapping the partial word before the caret for the whole
//    word, followed by an empty `compositionend` in the same task (shared/text-prediction.ts). The replacement is held for
//    one task: a `compositionend` drops it (WebKit keeps drawing the gray text outside the DOM), and only a replacement no
//    `compositionend` followed (a word picked from the completion list) is applied, and only if nothing changed meanwhile.
//    Committing the prediction at once made it real text, so the next letter typed landed after it ("realistic c").
// 2. The range must point at the text it names. The target range is checked against the document before anything is
//    replaced (inside the editor, resolvable, within one textblock, and the DOM text under it equal to the document text
//    there); if it does not, nothing is replaced: one lost correction is better than text replaced in the wrong place.
// 3. A replacement takes the marks of the word it replaces (a bare text node would drop them), never the stored marks: a bold
//    the user toggled at the caret is for the next letter they type, so it stays off the corrected word and is kept for that
//    letter (`replaceKeepingWordMarks`).

import { Mark, type Node as ProseNode } from '@milkdown/kit/prose/model';
import { type EditorState, Selection, type Transaction } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { isWordCompletionShape, type ReplacementInputLike, type TargetRangeLike } from '../../shared/text-prediction';
import {
  logCompositionEnd,
  logReplacementDecision,
  logReplacementResult,
  logReplacementTarget,
} from './autocorrect-diag';
import {
  isNativeQuoteSubstitution,
  isSmartQuotesEnabled,
  plainEquivalentOf,
  runSmartQuoteInputRules,
} from './smart-quotes-plugin';

/** A word completion held for one task, waiting to learn whether it was an inline prediction (a `compositionend` follows). */
interface PendingCompletion {
  /** The whole predicted word. */
  text: string;
  /** The partial word it replaces. */
  from: number;
  to: number;
  /** The document and caret when it arrived: it is applied only if both are still the same. */
  doc: ProseNode;
  selFrom: number;
}

let pendingCompletion: PendingCompletion | null = null;
let pendingTimer: ReturnType<typeof setTimeout> | null = null;

function clearPending(): void {
  if (pendingTimer !== null) clearTimeout(pendingTimer);
  pendingTimer = null;
  pendingCompletion = null;
}

/**
 * A transaction that replaces [from, to] with `text` in the marks of the text it replaces, leaves the caret after it, and
 * scrolls it into view. Not `tr.insertText`: that prefers the stored marks, so a bold toggled at the caret would land on the
 * corrected word. The stored marks themselves are kept (a step clears them, so they are set again) for the next letter typed.
 */
function replaceKeepingWordMarks(state: EditorState, from: number, to: number, text: string): Transaction {
  const $from = state.doc.resolve(from);
  // The marks `insertText` uses when there are no stored marks.
  const marks = from === to ? $from.marks() : ($from.marksAcross(state.doc.resolve(to)) ?? Mark.none);
  const tr = state.tr.replaceWith(from, to, state.schema.text(text, marks));
  // As `insertText`: a selection the replacement covered ends as a caret after the new text.
  if (!tr.selection.empty) tr.setSelection(Selection.near(tr.selection.$to));
  if (state.storedMarks) tr.setStoredMarks(state.storedMarks);
  return tr.scrollIntoView();
}

/** One task after a word completion arrived with no `compositionend`: a pick from the completion list, applied if nothing changed. */
function applyPending(view: EditorView): void {
  const pending = pendingCompletion;
  pendingTimer = null;
  pendingCompletion = null;
  if (!pending) return;
  const { selection } = view.state;
  const unchanged =
    !view.isDestroyed &&
    view.editable &&
    view.state.doc === pending.doc &&
    selection.empty &&
    selection.from === pending.selFrom;
  if (!unchanged) {
    logReplacementDecision(view, 'completion-stale', pending.from, pending.to);
    return;
  }
  view.dispatch(replaceKeepingWordMarks(view.state, pending.from, pending.to, pending.text));
  logReplacementDecision(view, 'completion-applied', pending.from, pending.from + pending.text.length);
  logReplacementResult(view, pending.from, pending.text);
}

/** Whether [from, to] lies inside one textblock. */
function inOneTextblock(view: EditorView, from: number, to: number): boolean {
  const $from = view.state.doc.resolve(from);
  const $to = view.state.doc.resolve(to);
  return $from.parent.isTextblock && $from.sameParent($to);
}

/**
 * The document span a target range names, or null when it does not name one reliably: an end outside the editor (a node the
 * spelling underline's re-render detached still resolves to its old position, and its stale text would match), an end that
 * cannot be resolved, a span across textblocks, or DOM text under the range that differs from the document text there.
 */
function resolveTargetRange(view: EditorView, range: TargetRangeLike): { from: number; to: number } | null {
  if (!view.dom.contains(range.startContainer) || !view.dom.contains(range.endContainer)) return null;
  try {
    const from = view.posAtDOM(range.startContainer, range.startOffset);
    const to = view.posAtDOM(range.endContainer, range.endOffset);
    if (from > to || !inOneTextblock(view, from, to)) return null;
    const domRange = view.dom.ownerDocument.createRange();
    domRange.setStart(range.startContainer, range.startOffset);
    domRange.setEnd(range.endContainer, range.endOffset);
    if (domRange.toString() !== view.state.doc.textBetween(from, to)) return null;
    return { from, to };
  } catch {
    return null;
  }
}

/** Handle one `beforeinput` of type `insertReplacementText` in the Rich Text editor. */
export function handleReplacementBeforeInput(view: EditorView, e: ReplacementInputLike): void {
  // Cancelled first, before any position is read: WebKit's own replacement must never reach the DOM.
  e.preventDefault();

  // Get the replacement text from the event
  const replacement = e.dataTransfer?.getData('text/plain') || e.data || '';
  if (!replacement) return;

  if (isNativeQuoteSubstitution(replacement)) {
    // WebKit's own quote-curling attempt (see smart-quotes-fix plan). Our own
    // smartQuotesPlugin already owns quote-curling; WebKit's attempt is discarded
    // unconditionally here — whether the toggle is on (its own InputRule already
    // produced the correct result via the ordinary typing path, so WebKit's
    // replacement is redundant/stale) or off (WebKit's attempt must simply be
    // thrown away for "off" to mean anything, since there's no public WKWebView
    // API to disable the native substitution at the source).
    //
    // The exact event sequence this relies on — an ordinary `insertText` landing
    // first via the normal InputRule pipeline, then this async
    // `insertReplacementText` — could not be empirically confirmed (this
    // environment's build/test host had its screen locked, so no real OS-level
    // keystroke synthesis into a running build was possible; see the smart-quotes-fix
    // plan's Step 0a). Handling both possible sequences defensively rather than
    // assuming one:
    // The quote's range is the target range WebKit attached, or the selection when it attached none or its ends cannot be
    // resolved (`posAtDOM` throws, e.g. on a node the spelling underline's re-render replaced): the keystroke still lands.
    const quoteRanges = e.getTargetRanges();
    let { from: startPos, to: endPos } = view.state.selection;
    if (quoteRanges.length > 0) {
      const range = quoteRanges[0];
      try {
        const start = view.posAtDOM(range.startContainer, range.startOffset);
        const end = view.posAtDOM(range.endContainer, range.endOffset);
        startPos = start;
        endPos = end;
      } catch {
        // Unresolvable: the selection above stands.
      }
    }

    if (startPos !== endPos) {
      // Non-collapsed range: a character already occupies this range, meaning an
      // ordinary insertText already landed here via the normal path (two-event
      // model) — either smartQuotesPlugin already curled it (toggle on) or it's
      // still the plain character (toggle off). Either way this native replacement
      // is redundant/stale — discard it outright, changing nothing.
      return;
    }

    // Collapsed range: nothing was inserted here by an ordinary path first —
    // evidence of a single-event model for this keystroke. A discard-only
    // interceptor would leave the keystroke dead (no character inserted at all), so
    // drive the insertion ourselves: run it through the same InputRule resolution
    // real typing would use (toggle on, so curling can still happen from context),
    // or insert it plainly (toggle off).
    //
    // Processed one character at a time — exactly as real keystrokes would arrive
    // — rather than as a single dispatcher call over the whole plain string. Each
    // smartQuotes InputRule only ever matches a single trailing character, so if
    // `replacement` is multi-character (isNativeQuoteSubstitution permits this),
    // one call with the whole string would always fail the length check inside
    // runSmartQuoteInputRules and silently fall back to inserting it straight —
    // even with the toggle on. Looping re-derives the current cursor position from
    // view.state after each dispatch, so each character sees the real, up-to-date
    // document (including whatever curly quote the previous character produced).
    const plain = plainEquivalentOf(replacement);
    const smartQuotesEnabled = isSmartQuotesEnabled();
    let pos = startPos;
    for (const ch of plain) {
      const inputRuleTr = smartQuotesEnabled ? runSmartQuoteInputRules(view.state, pos, pos, ch) : null;
      view.dispatch(inputRuleTr ?? view.state.tr.insertText(ch, pos, pos));
      pos = view.state.selection.to;
    }
    return;
  }

  // The range being replaced: the target range WebKit attached, or, when it attached none, the selection, but only a non-empty
  // one. A collapsed caret names no text: replacing it would put the word beside the text it was meant to replace
  // ("realisti" + "realistic" -> "realistirealistic").
  const ranges = e.getTargetRanges();
  const path = ranges.length > 0 ? 'targetRange' : 'selection';
  const { selection } = view.state;
  const span =
    ranges.length > 0
      ? resolveTargetRange(view, ranges[0])
      : !selection.empty && inOneTextblock(view, selection.from, selection.to)
        ? { from: selection.from, to: selection.to }
        : null;
  if (!span) {
    logReplacementDecision(view, 'range-mismatch');
    return;
  }
  const { from, to } = span;
  logReplacementTarget(view, path, from, to, replacement);

  const replacedText = view.state.doc.textBetween(from, to);
  if (isWordCompletionShape(replacedText, replacement, selection.empty && selection.from === to)) {
    // Maybe an inline prediction: hold it for one task to see whether a compositionend follows.
    clearPending();
    pendingCompletion = { text: replacement, from, to, doc: view.state.doc, selFrom: selection.from };
    pendingTimer = setTimeout(() => applyPending(view), 0);
    logReplacementDecision(view, 'prediction-pending', from, to);
    return;
  }

  view.dispatch(replaceKeepingWordMarks(view.state, from, to, replacement));
  logReplacementResult(view, from, replacement);
}

/**
 * A `compositionend` on the editor. One that follows a held word completion in the same task marks it as an inline
 * prediction: it is dropped, and the gray text WebKit draws stays out of the document.
 */
function handleCompositionEnd(view: EditorView, e: CompositionEvent): void {
  const pending = pendingCompletion;
  logCompositionEnd(view, e.data?.length ?? 0, pending !== null);
  if (!pending) return;
  clearPending();
  logReplacementDecision(view, 'prediction-dropped', pending.from, pending.to);
}

/** Listens for the `compositionend` that marks a held word completion as an inline prediction. main.ts calls it once per view. */
export function installReplacementCompositionEnd(view: EditorView): void {
  view.dom.addEventListener('compositionend', (e: CompositionEvent) => handleCompositionEnd(view, e));
}
