// Diagnostics for what the page does around the caret just after a key (t-717a0bc5, the autocorrection bubble on an unfinished
// word). WebKit drops an inline word prediction on its way in when the page's text or selection changed since it was asked for,
// and an empty `compositionend` then ends it; with no prediction on offer, the 300 ms correction timer shows the bubble instead.
// What in the page makes that change is not known: a ProseMirror redraw of the caret's text node, a write to the DOM selection, a
// plugin transaction, a decoration change, or a busy main thread. So for WATCH_WINDOW_MS after every keydown, compositionstart
// and compositionend these lines record, through the same route as the other autocorrect lines:
//
//   key-latency ms=<n> kind=<k> [mods=<m>] composing=<bool> gap=<ms> w=<n>      (every keydown in the editor; opens a window)
//   compositionstart dataLen=<n> kind=<k> composing=<bool> selection=<from>-<to> sinceKey=<ms> w=<n> (opens a window)
//   compositionupdate dataLen=<n> kind=<k> composing=<bool> sinceKey=<ms> w=<n|none>
//   watch-open reason=compositionend sinceKey=<ms> w=<n>
//   beforeinput type=<inputType> dataLen=<n> dataKind=<k> ranges=[<from>-<to> | ...] selection=<from>-<to> composing=<bool> ...
//   tr docChanged=<bool> selectionSet=<bool> steps=<n> stepKinds=<kind:count,...> meta=<keys> [uiEvent=<v>] touchesCaretBlock=<yes|no|n/a> ...
//   dom-mutation kind=<characterData|childList|attributes> target=<node> [attr=<name>] addedNodes=<n> removedNodes=<n>
//       caretTextNodeReplaced=<yes|no> [caretTextNodeMoved=yes] [onCaretTextNode=yes] ...
//       (replaced: the text node that held the DOM selection was taken out by this record and is no longer in the page; moved: it
//       was taken out and put back elsewhere; onCaretTextNode: the record is a change to that text node itself)
//   dom-selection-write method=<Selection method> at=<pos> sameTextNode=<yes|no> ...
//   selectionchange anchor=<pos> head=<pos> fromTransaction=<yes|no> domWrites=<n> ...
//   decorations-changed source=spellcheck caretBlock=yes count=<before>-><after> spans=[<from>-<to>,...] ...
//   trace-capped w=<n> lines=<n>
//   watch-closed w=<n> lines=<n> sinceKey=<ms>
//
// The lines marked "..." end in `sinceKey=<ms> w=<n>` (milliseconds since the last keydown in the editor; the window's number) and
// are written only while a window is open, at most WATCH_LINE_CAP of them per window. Every keydown starts a new window number
// and a new count. DOM mutations are reported only inside the caret's textblock; they arrive in batches, after the transaction
// ProseMirror made from them, so a `characterData` on the caret's text node is normally the browser's own typing.
//
// Same rules as autocorrect-diag.ts (t-561c4083): written only while the typing trace is on, nothing read while it is off, and no
// line holds document text or a typed character: positions, lengths, kinds, node and class names, attribute names, plugin keys and
// milliseconds only. Logging only: nothing here changes what the editor does (the DOM-selection wrappers call the original method
// with the same arguments and return its result).
//
// While the trace is off nothing here schedules or installs anything: the editor's own listeners return at once, and no timer,
// MutationObserver, document listener or DOM-selection wrapper exists. They are put in place when a window opens (which needs the
// trace on) and taken away when it closes, and everything, the editor's listeners included, is removed when the view is destroyed.

import type { EditorState, Transaction } from '@milkdown/kit/prose/state';
import {
  AddMarkStep,
  AddNodeMarkStep,
  AttrStep,
  DocAttrStep,
  RemoveMarkStep,
  RemoveNodeMarkStep,
  ReplaceAroundStep,
  ReplaceStep,
  type Step,
} from '@milkdown/kit/prose/transform';
import type { DecorationSet, EditorView } from '@milkdown/kit/prose/view';
import { diagLog, kindOf, noteKeydownTime, positionOf, sinceKeyText } from './autocorrect-diag';
import { spellcheckPluginKey } from './spellcheck-plugin';
import { isTraceTypingOn } from './typing-trace';

/** How long a window stays open after the keydown or composition event that opened it. */
export const WATCH_WINDOW_MS = 600;
/** The most lines one window writes (keydown and composition lines are not counted); then one `trace-capped` line. */
export const WATCH_LINE_CAP = 200;

let watchedView: EditorView | null = null;
let observer: MutationObserver | null = null;
let windowOpen = false;
let windowId = 0;
let windowLines = 0;
let windowCapped = false;
let closeTimer: ReturnType<typeof setTimeout> | null = null;
/** The text node that held the DOM selection, and the DOM of the caret's textblock, the last time they were looked at. */
let caretTextNode: Node | null = null;
let caretBlockDom: Node | null = null;
/** Since the last `selectionchange`: whether a transaction set the selection, and how many times the DOM selection was written. */
let selectionTxSinceSelectionChange = false;
let domSelectionWritesSinceSelectionChange = 0;
/** The document whose `selectionchange` the open window listens to. */
let windowDocument: Document | null = null;
/** The DOM selection's writing methods as they were before the open window wrapped them (empty while no window is open). */
const unwrappedSelectionMethods = new Map<string, unknown>();
/** Takes the installed watch off its view (`installAutocorrectWatch`); null when none is installed. */
let uninstallCurrent: (() => void) | null = null;

function watching(): boolean {
  return windowOpen && isTraceTypingOn() && watchedView !== null && !watchedView.isDestroyed;
}

/** One counted line of the open window, ending in `sinceKey=<ms> w=<n>`. */
function watchLine(msg: string): void {
  if (windowCapped) return;
  if (windowLines >= WATCH_LINE_CAP) {
    windowCapped = true;
    diagLog(`trace-capped w=${windowId} lines=${windowLines}`);
    return;
  }
  windowLines += 1;
  diagLog(`${msg} sinceKey=${sinceKeyText()} w=${windowId}`);
}

/** The caret's textblock as [before, after] node positions, or null when the caret is not in a textblock. */
function caretBlockRange(state: EditorState): { from: number; to: number } | null {
  const $head = state.selection.$head;
  if ($head.depth === 0 || !$head.parent.isTextblock) return null;
  return { from: $head.before(), to: $head.after() };
}

/** Remember the text node holding the DOM selection and the caret's textblock DOM, to compare mutations against. */
function rememberCaret(view: EditorView): void {
  const anchor = view.dom.ownerDocument.getSelection()?.anchorNode ?? null;
  caretTextNode = anchor && anchor.nodeType === Node.TEXT_NODE && view.dom.contains(anchor) ? anchor : null;
  const block = caretBlockRange(view.state);
  try {
    caretBlockDom = block ? view.nodeDOM(block.from) : null;
  } catch {
    caretBlockDom = null;
  }
}

/** Open a new window (only ever called with the trace on), putting the observer, the listener and the wrappers in place. */
function openWindow(view: EditorView): void {
  windowId += 1;
  windowLines = 0;
  windowCapped = false;
  if (!windowOpen) {
    windowOpen = true;
    selectionTxSinceSelectionChange = false;
    domSelectionWritesSinceSelectionChange = 0;
    observer ??= new MutationObserver((records) => onMutations(records));
    observer.observe(view.dom, { childList: true, characterData: true, attributes: true, subtree: true });
    windowDocument = view.dom.ownerDocument;
    windowDocument.addEventListener('selectionchange', onSelectionChange);
    wrapSelectionWrites();
  }
  rememberCaret(view);
  if (closeTimer !== null) clearTimeout(closeTimer);
  closeTimer = setTimeout(() => endWindow(true), WATCH_WINDOW_MS);
}

/**
 * Close the open window and take away everything it put in place. `report`: write the mutations still queued and the
 * `watch-closed` line (the window's own timer); without it (the view is being destroyed) they are dropped.
 */
function endWindow(report: boolean): void {
  if (closeTimer !== null) clearTimeout(closeTimer);
  closeTimer = null;
  if (!windowOpen) return;
  if (observer) {
    const pending = observer.takeRecords();
    if (report && pending.length > 0) onMutations(pending);
    observer.disconnect();
  }
  windowOpen = false;
  windowDocument?.removeEventListener('selectionchange', onSelectionChange);
  windowDocument = null;
  unwrapSelectionWrites();
  caretTextNode = null;
  caretBlockDom = null;
  if (report && isTraceTypingOn())
    diagLog(`watch-closed w=${windowId} lines=${windowLines} sinceKey=${sinceKeyText()}`);
}

/** The kind of key, never the key itself: the same kinds as the Swift `[TYPING-TRACE] key` line, plus `process` and `dead`. */
export function keyKindOf(e: KeyboardEvent): string {
  switch (e.key) {
    case 'Backspace':
      return 'backspace';
    case 'Delete':
      return 'delete';
    case 'Enter':
      return 'return';
    case 'Tab':
      return 'tab';
    case 'Escape':
      return 'escape';
    case 'ArrowLeft':
    case 'ArrowRight':
    case 'ArrowUp':
    case 'ArrowDown':
      return 'arrow';
    case 'Process':
      return 'process';
    case 'Dead':
      return 'dead';
    default:
      return [...e.key].length === 1 ? 'char' : 'other';
  }
}

function modsOf(e: KeyboardEvent): string {
  const held = [e.metaKey && 'cmd', e.altKey && 'opt', e.ctrlKey && 'ctrl', e.shiftKey && 'shift'].filter(Boolean);
  return held.length > 0 ? ` mods=${held.join('+')}` : '';
}

function onKeydown(view: EditorView, e: KeyboardEvent): void {
  if (!isTraceTypingOn() || view.isDestroyed) return;
  const now = performance.now();
  const gap = sinceKeyText(now);
  noteKeydownTime(now);
  openWindow(view);
  diagLog(
    `key-latency ms=${Math.round(now - e.timeStamp)} kind=${keyKindOf(e)}${modsOf(e)} composing=${e.isComposing === true} ` +
      `gap=${gap} w=${windowId}`
  );
}

function onCompositionStart(view: EditorView, e: CompositionEvent): void {
  if (!isTraceTypingOn() || view.isDestroyed) return;
  openWindow(view);
  const data = e.data ?? '';
  const { from, to } = view.state.selection;
  diagLog(
    `compositionstart dataLen=${data.length} kind=${kindOf(data)} composing=${view.composing} selection=${from}-${to} ` +
      `sinceKey=${sinceKeyText()} w=${windowId}`
  );
}

function onCompositionUpdate(view: EditorView, e: CompositionEvent): void {
  if (!isTraceTypingOn() || view.isDestroyed) return;
  const data = e.data ?? '';
  diagLog(
    `compositionupdate dataLen=${data.length} kind=${kindOf(data)} composing=${view.composing} ` +
      `sinceKey=${sinceKeyText()} w=${windowOpen ? windowId : 'none'}`
  );
}

function onCompositionEnd(view: EditorView): void {
  if (!isTraceTypingOn() || view.isDestroyed) return;
  openWindow(view);
  diagLog(`watch-open reason=compositionend sinceKey=${sinceKeyText()} w=${windowId}`);
}

function onBeforeInput(view: EditorView, e: InputEvent): void {
  if (!watching()) return;
  const data = e.data ?? e.dataTransfer?.getData('text/plain') ?? '';
  const ranges = e
    .getTargetRanges()
    .map((r) => `${positionOf(view, r.startContainer, r.startOffset)}-${positionOf(view, r.endContainer, r.endOffset)}`)
    .join(' | ');
  const { from, to } = view.state.selection;
  watchLine(
    `beforeinput type=${e.inputType} dataLen=${data.length} dataKind=${kindOf(data)} ranges=[${ranges}] ` +
      `selection=${from}-${to} composing=${view.composing}`
  );
  // The DOM before the browser applies this input: a text node it replaces is reported as the caret's.
  rememberCaret(view);
}

function stepKind(step: Step): string {
  if (step instanceof ReplaceStep) return 'replace';
  if (step instanceof ReplaceAroundStep) return 'replaceAround';
  if (step instanceof AddMarkStep) return 'addMark';
  if (step instanceof RemoveMarkStep) return 'removeMark';
  if (step instanceof AttrStep) return 'attr';
  if (step instanceof DocAttrStep) return 'docAttr';
  if (step instanceof AddNodeMarkStep) return 'addNodeMark';
  if (step instanceof RemoveNodeMarkStep) return 'removeNodeMark';
  return 'other';
}

function stepKindCounts(tr: Transaction): string {
  const counts = new Map<string, number>();
  for (const step of tr.steps) {
    const kind = stepKind(step);
    counts.set(kind, (counts.get(kind) ?? 0) + 1);
  }
  return counts.size === 0 ? 'none' : [...counts].map(([kind, n]) => `${kind}:${n}`).join(',');
}

/** Whether any step of `tr` changes the caret's textblock (its text, its marks, or the node itself): yes, no, or n/a. */
function touchesCaretBlock(state: EditorState, tr: Transaction): 'yes' | 'no' | 'n/a' {
  const block = caretBlockRange(state);
  if (!block) return 'n/a';
  for (let i = 0; i < tr.steps.length; i++) {
    // The block's span in the document this step applies to.
    const before = tr.mapping.slice(0, i);
    const from = before.map(block.from, 1);
    const to = before.map(block.to, -1);
    const step = tr.steps[i] as Step & { from?: unknown; to?: unknown; pos?: unknown };
    let start: number;
    let end: number;
    if (typeof step.from === 'number' && typeof step.to === 'number') {
      start = step.from;
      end = step.to;
    } else if (typeof step.pos === 'number') {
      start = step.pos;
      end = step.pos + 1;
    } else {
      continue; // a document attribute: no position
    }
    if (start === end ? start > from && start < to : start < to && end > from) return 'yes';
  }
  return 'no';
}

/**
 * Called by the editor's dispatch (main.ts) before a transaction is applied. Logs it while a window is open and returns the
 * state before it, for `noteWatchedTransactionApplied`; returns null (and reads nothing) otherwise.
 */
export function noteWatchedTransaction(view: EditorView, tr: Transaction): EditorState | null {
  if (!watching()) return null;
  if (tr.selectionSet) selectionTxSinceSelectionChange = true;
  // The DOM before this transaction redraws it: a text node it replaces is reported as the caret's.
  rememberCaret(view);
  const meta = Object.keys((tr as unknown as { meta?: Record<string, unknown> }).meta ?? {});
  const uiEvent = tr.getMeta('uiEvent');
  const uiEventPart = typeof uiEvent === 'string' && /^[\w-]+$/.test(uiEvent) ? ` uiEvent=${uiEvent}` : '';
  watchLine(
    `tr docChanged=${tr.docChanged} selectionSet=${tr.selectionSet} steps=${tr.steps.length} ` +
      `stepKinds=${stepKindCounts(tr)} meta=${meta.length > 0 ? meta.join(',') : 'none'}${uiEventPart} ` +
      `touchesCaretBlock=${touchesCaretBlock(view.state, tr)}`
  );
  return view.state;
}

/** The decorations of `set` that lie on [from, to], as sorted `from-to` spans. */
function spansOn(set: DecorationSet, from: number, to: number): string[] {
  return set
    .find(from, to)
    .map((d) => `${d.from}-${d.to}`)
    .sort();
}

/**
 * Called by the editor's dispatch (main.ts) after a transaction `noteWatchedTransaction` logged was applied: logs a change of the
 * spellcheck decorations on the caret's textblock (the decorations before, carried through the transaction, against those after).
 */
export function noteWatchedTransactionApplied(view: EditorView, before: EditorState, tr: Transaction): void {
  if (!watching()) return;
  const was = spellcheckPluginKey.getState(before) as DecorationSet | undefined;
  const now = spellcheckPluginKey.getState(view.state) as DecorationSet | undefined;
  if (!was || !now || was === now) return;
  const block = caretBlockRange(view.state);
  if (!block) return;
  const wasSpans = spansOn(tr.docChanged ? was.map(tr.mapping, tr.doc) : was, block.from, block.to);
  const nowSpans = spansOn(now, block.from, block.to);
  if (wasSpans.join(',') === nowSpans.join(',')) return;
  watchLine(
    `decorations-changed source=spellcheck caretBlock=yes count=${wasSpans.length}->${nowSpans.length} ` +
      `spans=[${nowSpans.join(',')}]`
  );
}

/** A DOM node as its name and up to four class names: never its text. */
function describeNode(node: Node): string {
  if (node.nodeType === Node.TEXT_NODE) return '#text';
  if (!(node instanceof Element)) return node.nodeName;
  const classes = [...node.classList].slice(0, 4);
  return `${node.nodeName}${classes.map((c) => `.${c}`).join('')}`;
}

/** Whether a mutation record touches the caret's textblock (as it is now, or as it was when last looked at). */
function inCaretBlock(record: MutationRecord, blocks: Node[]): boolean {
  if (blocks.some((b) => b === record.target || b.contains(record.target))) return true;
  if (record.type !== 'childList') return false;
  const moved = [...Array.from(record.addedNodes), ...Array.from(record.removedNodes)];
  return moved.some((n) => blocks.some((b) => n === b || n.contains(b)));
}

function onMutations(records: MutationRecord[]): void {
  const view = watchedView;
  if (!view || !watching()) return;
  const blocks: Node[] = [];
  const block = caretBlockRange(view.state);
  try {
    const current = block ? view.nodeDOM(block.from) : null;
    if (current) blocks.push(current);
  } catch {
    // no DOM for the block: only the remembered one is compared
  }
  if (caretBlockDom && !blocks.includes(caretBlockDom)) blocks.push(caretBlockDom);
  for (const record of records) {
    if (!inCaretBlock(record, blocks)) continue;
    const caretNode = caretTextNode;
    // Taken out by this record: replaced when it is no longer in the page now, moved when it was put back elsewhere (an outer
    // decoration wraps the existing text node in a span by moving it).
    const removed =
      caretNode !== null && Array.from(record.removedNodes).some((n) => n === caretNode || n.contains(caretNode));
    const replaced = removed && !caretNode.isConnected;
    const moved = removed && caretNode.isConnected ? ' caretTextNodeMoved=yes' : '';
    const attr = record.type === 'attributes' ? ` attr=${record.attributeName}` : '';
    const onCaret = caretNode !== null && record.target === caretNode ? ' onCaretTextNode=yes' : '';
    watchLine(
      `dom-mutation kind=${record.type} target=${describeNode(record.target)}${attr} addedNodes=${record.addedNodes.length} ` +
        `removedNodes=${record.removedNodes.length} caretTextNodeReplaced=${replaced ? 'yes' : 'no'}${moved}${onCaret}`
    );
  }
  rememberCaret(view);
}

function onSelectionChange(): void {
  const view = watchedView;
  if (!view || !watching()) return;
  const fromTransaction = selectionTxSinceSelectionChange;
  const domWrites = domSelectionWritesSinceSelectionChange;
  selectionTxSinceSelectionChange = false;
  domSelectionWritesSinceSelectionChange = 0;
  const sel = view.dom.ownerDocument.getSelection();
  if (!sel?.anchorNode || !sel.focusNode || !view.dom.contains(sel.anchorNode)) return;
  watchLine(
    `selectionchange anchor=${positionOf(view, sel.anchorNode, sel.anchorOffset)} ` +
      `head=${positionOf(view, sel.focusNode, sel.focusOffset)} fromTransaction=${fromTransaction ? 'yes' : 'no'} ` +
      `domWrites=${domWrites}`
  );
  rememberCaret(view);
}

/** The Selection methods that write the DOM selection (ProseMirror uses collapse, extend, removeAllRanges and addRange). */
const SELECTION_WRITERS = [
  'addRange',
  'collapse',
  'collapseToEnd',
  'collapseToStart',
  'empty',
  'extend',
  'modify',
  'removeAllRanges',
  'removeRange',
  'selectAllChildren',
  'setBaseAndExtent',
  'setPosition',
] as const;

/** Log a write to the DOM selection in or out of the editor, made while a window is open. */
function noteSelectionWrite(view: EditorView, sel: Selection, method: string, wasInEditor: boolean): void {
  const anchor = sel.anchorNode;
  const nowInEditor = anchor !== null && view.dom.contains(anchor);
  if (!wasInEditor && !nowInEditor) return;
  domSelectionWritesSinceSelectionChange += 1;
  const at = nowInEditor && anchor ? positionOf(view, anchor, sel.anchorOffset) : 'none';
  watchLine(`dom-selection-write method=${method} at=${at} sameTextNode=${anchor === caretTextNode ? 'yes' : 'no'}`);
}

/** Wrap the DOM selection's writing methods while a window is open, so a write in it is logged. */
function wrapSelectionWrites(): void {
  if (unwrappedSelectionMethods.size > 0) return;
  const proto = globalThis.Selection?.prototype as unknown as Record<string, unknown> | undefined;
  if (!proto) return;
  for (const method of SELECTION_WRITERS) {
    const original = proto[method];
    if (typeof original !== 'function') continue;
    unwrappedSelectionMethods.set(method, original);
    proto[method] = function (this: Selection, ...args: unknown[]): unknown {
      if (!watching()) return original.apply(this, args);
      const view = watchedView as EditorView;
      const wasInEditor = this.anchorNode !== null && view.dom.contains(this.anchorNode);
      const result = original.apply(this, args);
      noteSelectionWrite(view, this, method, wasInEditor);
      return result;
    };
  }
}

/** Put the DOM selection's writing methods back as they were. */
function unwrapSelectionWrites(): void {
  const proto = globalThis.Selection?.prototype as unknown as Record<string, unknown> | undefined;
  if (proto) for (const [method, original] of unwrappedSelectionMethods) proto[method] = original;
  unwrappedSelectionMethods.clear();
}

/**
 * Install the watch for `view` (main.ts calls it once per view, before its own beforeinput listener, so a beforeinput is logged
 * before the transactions it leads to). Its listeners are on the editor's own element and return at once while the typing trace
 * is off. Destroying the view takes the watch off it: the listeners, and an open window with its timer, observer, document
 * listener and DOM-selection wrappers. A watch installed for another view replaces this one the same way.
 */
export function installAutocorrectWatch(view: EditorView): void {
  uninstallCurrent?.();
  watchedView = view;
  const listeners: Array<[string, EventListener, boolean]> = [
    // Capture phase: ahead of ProseMirror's own keydown handler, so the latency is not inflated by its work.
    ['keydown', (e) => onKeydown(view, e as KeyboardEvent), true],
    ['beforeinput', (e) => onBeforeInput(view, e as InputEvent), false],
    ['compositionstart', (e) => onCompositionStart(view, e as CompositionEvent), false],
    ['compositionupdate', (e) => onCompositionUpdate(view, e as CompositionEvent), false],
    ['compositionend', () => onCompositionEnd(view), false],
  ];
  for (const [type, listener, capture] of listeners) view.dom.addEventListener(type, listener, capture);
  const uninstall = () => {
    if (uninstallCurrent !== uninstall) return;
    uninstallCurrent = null;
    endWindow(false);
    for (const [type, listener, capture] of listeners) view.dom.removeEventListener(type, listener, capture);
    if (watchedView === view) watchedView = null;
  };
  uninstallCurrent = uninstall;
  const destroy = view.destroy.bind(view);
  view.destroy = () => {
    uninstall();
    destroy();
  };
}
