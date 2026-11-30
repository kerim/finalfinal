// @vitest-environment jsdom
//
// The watch-window diagnostics around each key (t-717a0bc5; web/milkdown/src/autocorrect-watch.ts) and the fields this round added
// to the existing autocorrect lines (autocorrect-diag.ts). What is pinned: each new line kind appears with its fields for a
// keydown -> beforeinput -> transaction -> DOM mutation -> compositionend sequence; no line holds the typed word; nothing at all is
// posted, or read from the events, while the typing trace is off; the window closes WATCH_WINDOW_MS after the event that opened it;
// a mutation outside the caret's textblock is not reported; and one window writes at most WATCH_LINE_CAP counted lines.
//
// Harness: a plain ProseMirror EditorView in jsdom whose dispatchTransaction calls noteWatchedTransaction /
// noteWatchedTransactionApplied around the apply, the way main.ts's patched dispatch does (main.ts builds the whole editor at
// import, so the test cannot reach its own dispatch). A stand-in plugin under the real spellcheck plugin key holds the spellcheck
// decorations (the real plugin is a Milkdown `$prose` wrapper that needs the editor's context). Only setTimeout/clearTimeout are
// faked, so `vi.advanceTimersByTime(600)` is "600 ms later"; MutationObserver callbacks are microtasks, flushed with `flush()`.

import { Schema } from '@milkdown/kit/prose/model';
import { EditorState, Plugin, TextSelection } from '@milkdown/kit/prose/state';
import { Decoration, DecorationSet, EditorView } from '@milkdown/kit/prose/view';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { logUnusualInput } from '../autocorrect-diag';
import {
  installAutocorrectWatch,
  keyKindOf,
  noteWatchedTransaction,
  noteWatchedTransactionApplied,
  WATCH_LINE_CAP,
  WATCH_WINDOW_MS,
} from '../autocorrect-watch';
import { installReplacementCompositionEnd } from '../replacement-input';
import { spellcheckPluginKey } from '../spellcheck-plugin';
import { setTraceTyping } from '../typing-trace';

const WORD = 'Zyxquorbi';

const schema = new Schema({
  nodes: {
    doc: { content: 'paragraph+' },
    paragraph: { content: 'text*', toDOM: () => ['p', 0] },
    text: {},
  },
  marks: { strong: { toDOM: () => ['strong', 0] } },
});

/** Stand-in for the spellcheck plugin: its state is a DecorationSet, replaced by the spans a transaction's meta names. */
const spellcheckStandIn = new Plugin<DecorationSet>({
  key: spellcheckPluginKey,
  state: {
    init: () => DecorationSet.empty,
    apply(tr, set) {
      const spans = tr.getMeta(spellcheckPluginKey) as Array<{ from: number; to: number }> | undefined;
      if (spans)
        return DecorationSet.create(
          tr.doc,
          spans.map((s) => Decoration.inline(s.from, s.to, { class: 'spell-error' }))
        );
      return set.map(tr.mapping, tr.doc);
    },
  },
  props: {
    decorations(state) {
      return spellcheckPluginKey.getState(state) as DecorationSet;
    },
  },
});

let view: EditorView | null = null;
let host: HTMLElement | null = null;
let post: ReturnType<typeof vi.fn>;
let consoleLog: ReturnType<typeof vi.spyOn>;

/**
 * Two paragraphs, "a Zyxquorbi" (the paragraph is 0-13: "a " is 1-3, the word 3-12) and "other" (13-20, its text 14-19), the
 * caret at the end of the word (12), the DOM selection on the same spot, and the watch installed as main.ts installs it.
 */
function makeView(): EditorView {
  const doc = schema.node('doc', null, [
    schema.node('paragraph', null, [schema.text(`a ${WORD}`)]),
    schema.node('paragraph', null, [schema.text('other')]),
  ]);
  let state = EditorState.create({ doc, plugins: [spellcheckStandIn] });
  state = state.apply(state.tr.setSelection(TextSelection.create(state.doc, 12)));
  host = document.createElement('div');
  document.body.appendChild(host);
  const v = new EditorView(host, {
    state,
    dispatchTransaction(this: EditorView, tr) {
      const before = noteWatchedTransaction(this, tr);
      this.updateState(this.state.apply(tr));
      if (before) noteWatchedTransactionApplied(this, before, tr);
    },
  });
  installAutocorrectWatch(v);
  installReplacementCompositionEnd(v);
  document.getSelection()?.collapse(textNodeIn(v, 0), WORD.length + 2);
  view = v;
  return v;
}

function textNodeIn(v: EditorView, index: number): Text {
  let node: Node | null = v.dom.querySelectorAll('p')[index].firstChild;
  while (node && node.nodeType !== Node.TEXT_NODE) node = node.firstChild;
  if (!node) throw new Error(`no text node in paragraph ${index}`);
  return node as Text;
}

/** A keydown on the editor whose own timestamp is `ageMs` before now. */
function keydown(v: EditorView, init: KeyboardEventInit, ageMs = 0): void {
  const e = new KeyboardEvent('keydown', { bubbles: true, cancelable: true, ...init });
  Object.defineProperty(e, 'timeStamp', { value: performance.now() - ageMs });
  v.dom.dispatchEvent(e);
}

/** A beforeinput on the editor with `data`, whose target range is the collapsed point (node, offset). */
function beforeinput(v: EditorView, inputType: string, data: string | null, node: Node, offset: number) {
  const e = new InputEvent('beforeinput', { bubbles: true, cancelable: true, inputType, data });
  const getTargetRanges = vi.fn(() => [
    { startContainer: node, startOffset: offset, endContainer: node, endOffset: offset },
  ]);
  Object.defineProperty(e, 'getTargetRanges', { value: getTargetRanges });
  v.dom.dispatchEvent(e);
  return getTargetRanges;
}

const messages = (): string[] => post.mock.calls.map((call) => String(call[0].message));
const linesOf = (kind: string): string[] => messages().filter((m) => m.includes(`[AUTOCORRECT-DIAG] ${kind} `));

/** The lines `step` (and the MutationObserver callbacks it queues) wrote. */
async function linesFrom(step: () => void): Promise<string[]> {
  const before = messages().length;
  step();
  await flush();
  return messages().slice(before);
}

/** Lets the MutationObserver callbacks queued so far run. */
async function flush(): Promise<void> {
  await new Promise<void>((resolve) => queueMicrotask(resolve));
  await new Promise<void>((resolve) => queueMicrotask(resolve));
}

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
  post = vi.fn();
  (window as any).webkit = { messageHandlers: { errorHandler: { postMessage: post } } };
  consoleLog = vi.spyOn(console, 'log').mockImplementation(() => {});
});

afterEach(() => {
  // Close any open window (its timer) while the trace is still in whatever state the test left it.
  vi.advanceTimersByTime(WATCH_WINDOW_MS);
  vi.runOnlyPendingTimers();
  view?.destroy();
  view = null;
  host?.remove();
  host = null;
  vi.useRealTimers();
  setTraceTyping(false);
  delete (window as any).webkit;
  consoleLog.mockRestore();
});

describe('autocorrect watch window (t-717a0bc5)', () => {
  it('with the trace on, writes each new line kind with its fields for keydown, beforeinput, transactions, DOM mutations, selection writes and compositions', async () => {
    setTraceTyping(true);
    const v = makeView();
    const caretNode = textNodeIn(v, 0);

    keydown(v, { key: 't' }, 40);
    const key = linesOf('key-latency');
    expect(key).toHaveLength(1);
    expect(key[0]).toMatch(/key-latency ms=(\d+) kind=char composing=false gap=(none|\d+) w=\d+$/);
    expect(Number(/ms=(\d+)/.exec(key[0])?.[1])).toBeGreaterThanOrEqual(40);

    beforeinput(v, 'insertText', 't', caretNode, WORD.length + 2);
    expect(linesOf('beforeinput')).toEqual([
      expect.stringMatching(
        /beforeinput type=insertText dataLen=1 dataKind=word ranges=\[12-12\] selection=12-12 composing=false sinceKey=\d+ w=\d+$/
      ),
    ]);

    // The typed letter, as ProseMirror applies it: one replace step in the caret's paragraph; its redraw writes the text node.
    const typed = await linesFrom(() => v.dispatch(v.state.tr.insertText('t', 12)));
    expect(typed[0]).toMatch(
      /tr docChanged=true selectionSet=false steps=1 stepKinds=replace:1 meta=none touchesCaretBlock=yes sinceKey=\d+ w=\d+$/
    );
    expect(typed).toContainEqual(
      expect.stringMatching(
        /dom-mutation kind=characterData target=#text addedNodes=0 removedNodes=0 caretTextNodeReplaced=no onCaretTextNode=yes sinceKey=\d+ w=\d+$/
      )
    );

    // Spellcheck results underline the word: a plugin transaction with no steps, a decoration change on the caret's paragraph,
    // and a redraw that rebuilds the paragraph's text to put the word in a span, so the text node that held the caret is gone.
    const underlined = await linesFrom(() =>
      v.dispatch(v.state.tr.setMeta(spellcheckPluginKey, [{ from: 3, to: 13 }]))
    );
    expect(underlined[0]).toMatch(
      /tr docChanged=false selectionSet=false steps=0 stepKinds=none meta=spellcheck-decorations\$ touchesCaretBlock=no /
    );
    expect(underlined[1]).toMatch(
      /decorations-changed source=spellcheck caretBlock=yes count=0->1 spans=\[3-13\] sinceKey=\d+ w=\d+$/
    );
    expect(underlined).toContainEqual(
      expect.stringMatching(
        /dom-mutation kind=childList target=P addedNodes=0 removedNodes=1 caretTextNodeReplaced=yes /
      )
    );

    // Bold over the paragraph's text: a mark step in the caret's paragraph, and its redraw inside the paragraph. (No text node
    // holds the DOM selection now: it fell back to the paragraph when its text node went, and ProseMirror puts it back only while
    // it has focus, which a jsdom view does not.)
    const bolded = await linesFrom(() => v.dispatch(v.state.tr.addMark(1, 13, schema.marks.strong.create())));
    expect(bolded[0]).toMatch(
      /tr docChanged=true selectionSet=false steps=1 stepKinds=addMark:1 meta=none touchesCaretBlock=yes /
    );
    expect(bolded).toContainEqual(
      expect.stringMatching(
        /dom-mutation kind=childList target=STRONG addedNodes=1 removedNodes=0 caretTextNodeReplaced=no /
      )
    );

    // A selection transaction, then a write to the DOM selection, then the browser's selectionchange.
    const selected = await linesFrom(() => {
      v.dispatch(v.state.tr.setSelection(TextSelection.create(v.state.doc, 5)));
      document.getSelection()?.collapse(v.dom.querySelector('span.spell-error')?.firstChild as Text, 2);
      document.dispatchEvent(new Event('selectionchange'));
    });
    expect(selected).toEqual([
      expect.stringMatching(
        /tr docChanged=false selectionSet=true steps=0 stepKinds=none meta=none touchesCaretBlock=no /
      ),
      expect.stringMatching(/dom-selection-write method=collapse at=5 sameTextNode=no sinceKey=\d+ w=\d+$/),
      expect.stringMatching(/selectionchange anchor=5 head=5 fromTransaction=yes domWrites=1 sinceKey=\d+ w=\d+$/),
    ]);

    // An inline prediction's composition: start, an update carrying the predicted word, the empty end.
    v.dom.dispatchEvent(new CompositionEvent('compositionstart', { data: '' }));
    v.dom.dispatchEvent(new CompositionEvent('compositionupdate', { data: `${WORD}t` }));
    v.dom.dispatchEvent(new CompositionEvent('compositionend', { data: '' }));
    expect(linesOf('compositionstart')).toEqual([
      expect.stringMatching(
        /compositionstart dataLen=0 kind=empty composing=(true|false) selection=5-5 sinceKey=\d+ w=\d+$/
      ),
    ]);
    expect(linesOf('compositionupdate')).toEqual([
      expect.stringMatching(/compositionupdate dataLen=10 kind=word composing=(true|false) sinceKey=\d+ w=\d+$/),
    ]);
    expect(linesOf('watch-open')).toEqual([
      expect.stringMatching(/watch-open reason=compositionend sinceKey=\d+ w=\d+$/),
    ]);
    expect(linesOf('compositionend')).toEqual([
      expect.stringMatching(
        /compositionend dataLen=0 predictionWaiting=false composing=(true|false) selection=5-5 sinceKey=\d+/
      ),
    ]);

    vi.advanceTimersByTime(WATCH_WINDOW_MS);
    expect(linesOf('watch-closed')).toEqual([expect.stringMatching(/watch-closed w=\d+ lines=\d+ sinceKey=\d+$/)]);

    for (const message of messages()) {
      expect(message).not.toContain(WORD);
      expect(message).not.toContain('code=');
    }
  });

  it('writes nothing, and reads nothing from the events, while the trace is off', async () => {
    setTraceTyping(false);
    const v = makeView();
    keydown(v, { key: 't' });
    const ranges = beforeinput(v, 'insertText', 't', textNodeIn(v, 0), WORD.length + 2);
    v.dispatch(v.state.tr.insertText('t', 12));
    v.dispatch(v.state.tr.setMeta(spellcheckPluginKey, [{ from: 3, to: 13 }]));
    await flush();
    document.getSelection()?.collapse(textNodeIn(v, 1), 1);
    document.dispatchEvent(new Event('selectionchange'));
    v.dom.dispatchEvent(new CompositionEvent('compositionstart', { data: '' }));
    v.dom.dispatchEvent(new CompositionEvent('compositionupdate', { data: WORD }));
    v.dom.dispatchEvent(new CompositionEvent('compositionend', { data: '' }));
    vi.advanceTimersByTime(WATCH_WINDOW_MS);
    expect(post).not.toHaveBeenCalled();
    expect(consoleLog).not.toHaveBeenCalled();
    expect(ranges).not.toHaveBeenCalled();
  });

  it(`closes the window ${WATCH_WINDOW_MS} ms after the key that opened it`, () => {
    setTraceTyping(true);
    const v = makeView();
    const node = textNodeIn(v, 0);
    keydown(v, { key: 't' });
    vi.advanceTimersByTime(WATCH_WINDOW_MS - 1);
    beforeinput(v, 'insertText', 't', node, 1);
    expect(linesOf('beforeinput')).toHaveLength(1);
    expect(linesOf('watch-closed')).toHaveLength(0);

    vi.advanceTimersByTime(1);
    expect(linesOf('watch-closed')).toHaveLength(1);
    beforeinput(v, 'deleteContentBackward', null, node, 1);
    v.dispatch(v.state.tr.insertText('t', 12));
    expect(linesOf('beforeinput')).toHaveLength(1);
    expect(linesOf('tr')).toHaveLength(0);

    // A later key opens a new window, and the same input is written again.
    keydown(v, { key: 'Backspace' });
    beforeinput(v, 'deleteContentBackward', null, node, 1);
    expect(linesOf('beforeinput')[1]).toMatch(/beforeinput type=deleteContentBackward dataLen=0 dataKind=empty /);
    expect(linesOf('key-latency')[1]).toMatch(/kind=backspace /);
  });

  it('does not report a transaction or a DOM mutation in another paragraph as touching the caret block', async () => {
    setTraceTyping(true);
    const v = makeView();
    keydown(v, { key: 't' });
    // "other" is the second paragraph, 14-19; the caret is in the first.
    v.dispatch(v.state.tr.insertText('s', 19));
    await flush();
    expect(linesOf('tr')[0]).toMatch(/touchesCaretBlock=no /);
    expect(linesOf('dom-mutation')).toHaveLength(0);
  });

  it("says when the caret's text node was moved rather than replaced", async () => {
    setTraceTyping(true);
    const v = makeView();
    keydown(v, { key: 't' });
    // An underline over the whole of the paragraph's text: the redraw wraps the existing text node in a span, moving it.
    const lines = await linesFrom(() => v.dispatch(v.state.tr.setMeta(spellcheckPluginKey, [{ from: 1, to: 12 }])));
    expect(lines).toContainEqual(
      expect.stringMatching(
        /dom-mutation kind=childList target=P addedNodes=0 removedNodes=1 caretTextNodeReplaced=no caretTextNodeMoved=yes /
      )
    );
  });

  it(`writes at most ${WATCH_LINE_CAP} counted lines per window, then one trace-capped line; the next key starts a new count`, () => {
    setTraceTyping(true);
    const v = makeView();
    const node = textNodeIn(v, 0);
    keydown(v, { key: 't' });
    for (let i = 0; i < WATCH_LINE_CAP + 5; i++) beforeinput(v, 'insertText', 't', node, 1);
    expect(linesOf('beforeinput')).toHaveLength(WATCH_LINE_CAP);
    expect(linesOf('trace-capped')).toEqual([
      expect.stringMatching(new RegExp(`trace-capped w=\\d+ lines=${WATCH_LINE_CAP}$`)),
    ]);

    keydown(v, { key: 't' });
    beforeinput(v, 'insertText', 't', node, 1);
    expect(linesOf('beforeinput')).toHaveLength(WATCH_LINE_CAP + 1);
  });

  it('puts nothing in place outside a window, and takes everything back when the window closes or the view is destroyed', () => {
    const originalCollapse = Selection.prototype.collapse;
    const originalAddRange = Selection.prototype.addRange;

    // Trace off: a key, an input, a transaction, a composition and a selection write wrap nothing and leave no timer of the watch.
    setTraceTyping(false);
    const v = makeView();
    vi.runOnlyPendingTimers(); // jsdom's own selectionchange from makeView's DOM selection
    keydown(v, { key: 't' });
    beforeinput(v, 'insertText', 't', textNodeIn(v, 0), WORD.length + 2);
    v.dispatch(v.state.tr.insertText('t', 12));
    v.dom.dispatchEvent(new CompositionEvent('compositionend', { data: '' }));
    expect(Selection.prototype.collapse).toBe(originalCollapse);
    expect(Selection.prototype.addRange).toBe(originalAddRange);
    document.getSelection()?.collapse(textNodeIn(v, 1), 1);
    vi.runOnlyPendingTimers();
    expect(post).not.toHaveBeenCalled();

    // Trace on: a key opens a window, which wraps the DOM selection's writers until it closes.
    setTraceTyping(true);
    keydown(v, { key: 't' });
    expect(Selection.prototype.collapse).not.toBe(originalCollapse);
    vi.advanceTimersByTime(WATCH_WINDOW_MS);
    expect(linesOf('watch-closed')).toHaveLength(1);
    expect(Selection.prototype.collapse).toBe(originalCollapse);
    expect(Selection.prototype.addRange).toBe(originalAddRange);

    // A window still open when the view is destroyed is ended at once: the wrappers go, its timer never fires, and the
    // editor's listeners are gone with it.
    keydown(v, { key: 't' });
    expect(Selection.prototype.collapse).not.toBe(originalCollapse);
    const before = messages().length;
    v.destroy();
    view = null;
    expect(Selection.prototype.collapse).toBe(originalCollapse);
    vi.advanceTimersByTime(WATCH_WINDOW_MS);
    v.dom.dispatchEvent(new KeyboardEvent('keydown', { key: 't', bubbles: true }));
    document.dispatchEvent(new Event('selectionchange'));
    expect(messages().slice(before)).toEqual([]);
  });

  it('names the key kind and held modifiers without the key itself', () => {
    const kind = (init: KeyboardEventInit) => keyKindOf(new KeyboardEvent('keydown', init));
    expect(kind({ key: 'a' })).toBe('char');
    expect(kind({ key: ' ' })).toBe('char');
    expect(kind({ key: 'Backspace' })).toBe('backspace');
    expect(kind({ key: 'Delete' })).toBe('delete');
    expect(kind({ key: 'Enter' })).toBe('return');
    expect(kind({ key: 'Tab' })).toBe('tab');
    expect(kind({ key: 'Escape' })).toBe('escape');
    expect(kind({ key: 'ArrowLeft' })).toBe('arrow');
    expect(kind({ key: 'Process' })).toBe('process');
    expect(kind({ key: 'Dead' })).toBe('dead');
    expect(kind({ key: 'F5' })).toBe('other');

    setTraceTyping(true);
    const v = makeView();
    keydown(v, { key: 'z', metaKey: true, shiftKey: true });
    expect(linesOf('key-latency')[0]).toMatch(/kind=char mods=cmd\+shift composing=false /);
    expect(linesOf('key-latency')[0]).not.toMatch(/ z|=z/);
  });
});

describe('fields added to the existing autocorrect lines (t-717a0bc5)', () => {
  it('the unusual-input line says what kind of text the input carried', () => {
    setTraceTyping(true);
    const v = makeView();
    const paste = {
      inputType: 'insertFromPaste',
      data: null,
      dataTransfer: { getData: () => `${WORD} pasted sentence.` },
      getTargetRanges: () => [],
    } as unknown as InputEvent;
    logUnusualInput(v, paste);
    const lines = messages().filter((m) => m.includes('input type=insertFromPaste'));
    expect(lines).toEqual([expect.stringContaining('dataLen=26 dataKind=mixed dataNewlines=0')]);
    expect(lines[0]).not.toContain(WORD);
  });

  it('the compositionend line says how long after the last key it came', () => {
    setTraceTyping(true);
    const v = makeView();
    v.dom.dispatchEvent(new CompositionEvent('compositionend', { data: '' }));
    keydown(v, { key: 't' });
    vi.advanceTimersByTime(0);
    v.dom.dispatchEvent(new CompositionEvent('compositionend', { data: '' }));
    const ends = linesOf('compositionend');
    expect(ends).toHaveLength(2);
    for (const line of ends) expect(line).toMatch(/ sinceKey=(none|\d+)/);
    expect(ends[1]).toMatch(/ sinceKey=\d+/);
  });
});
