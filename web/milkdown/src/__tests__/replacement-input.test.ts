// @vitest-environment jsdom
//
// Rich Text handling of macOS text replacements (t-717a0bc5), web/milkdown/src/replacement-input.ts.
//
// The bug: when the user pauses mid-word, macOS shows the rest of a predicted word in gray. WebKit delivers that as a
// `beforeinput` `insertReplacementText` swapping the partial word before the caret for the whole word ("realisti" ->
// "realistic"), then an empty `compositionend` in the same task. The old handler committed every replacement at once, so the
// gray prediction became real text and the next letter typed landed after it ("realistic c"). It also dropped the word's marks
// and never checked that the target range still pointed at the text it named.
//
// Harness: a plain ProseMirror EditorView in jsdom (doc / paragraph / text and `em` and `strong` marks). The events are small
// fakes whose target ranges sit on real text nodes inside view.dom. The compositionend listener is installed by
// `installReplacementCompositionEnd`, the function main.ts calls (main.ts itself builds the whole editor at import, so the test
// cannot reach its call). Only setTimeout/clearTimeout are faked, so "one task later" is `vi.runAllTimers()`.
//
// Break patch (reproduces the old behaviour): in handleReplacementBeforeInput, delete the `if (isWordCompletionShape(...)) {...}`
// block, and in replaceKeepingWordMarks build the text node without marks (`state.schema.text(text)`). Predicted failures:
// case 1 "expected 'a realistic' to be 'a realisti'", case 4 "expected [] to deeply equal [ 'em' ]".

import { type Node as ProseNode, Schema } from '@milkdown/kit/prose/model';
import { EditorState, TextSelection } from '@milkdown/kit/prose/state';
import { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { ReplacementInputLike, TargetRangeLike } from '../../../shared/text-prediction';
import { logAfterTabInput, logTabKeydown } from '../autocorrect-diag';
import { handleReplacementBeforeInput, installReplacementCompositionEnd } from '../replacement-input';
import { setTraceTyping } from '../typing-trace';

const schema = new Schema({
  nodes: {
    doc: { content: 'paragraph+' },
    paragraph: { content: 'text*', toDOM: () => ['p', 0] },
    text: {},
  },
  marks: { em: { toDOM: () => ['em', 0] }, strong: { toDOM: () => ['strong', 0] } },
});

let view: EditorView | null = null;
let host: HTMLElement | null = null;

/** A view over `paragraphs`, mounted in the document, with the compositionend listener main.ts installs. */
function makeView(paragraphs: ProseNode[][], caret: number): EditorView {
  const doc = schema.node(
    'doc',
    null,
    paragraphs.map((content) => schema.node('paragraph', null, content))
  );
  let state = EditorState.create({ doc });
  state = state.apply(state.tr.setSelection(TextSelection.create(state.doc, caret)));
  host = document.createElement('div');
  document.body.appendChild(host);
  view = new EditorView(host, { state });
  installReplacementCompositionEnd(view);
  return view;
}

/** The text node of the `index`-th paragraph's `child`-th DOM child (descending into an `<em>`). */
function textNodeIn(v: EditorView, index: number, child = 0): Text {
  let node: Node | null = v.dom.querySelectorAll('p')[index].childNodes[child];
  while (node && node.nodeType !== Node.TEXT_NODE) node = node.firstChild;
  if (!node) throw new Error(`no text node in paragraph ${index}, child ${child}`);
  return node as Text;
}

function range(startContainer: Node, startOffset: number, endContainer: Node, endOffset: number): TargetRangeLike {
  return { startContainer, startOffset, endContainer, endOffset };
}

/**
 * A fake `insertReplacementText` beforeinput: `replacement` over `target` (none when null), carried in `data`, or only in
 * `dataTransfer` with `data` null, which is how WebKit sends it.
 */
function replacementEvent(
  replacement: string,
  target: TargetRangeLike | null,
  carrier: 'data' | 'dataTransfer' = 'data'
) {
  const preventDefault = vi.fn();
  const event: ReplacementInputLike = {
    inputType: 'insertReplacementText',
    data: carrier === 'data' ? replacement : null,
    dataTransfer:
      carrier === 'dataTransfer' ? { getData: (format: string) => (format === 'text/plain' ? replacement : '') } : null,
    getTargetRanges: () => (target ? [target] : []),
    preventDefault,
  };
  return { event, preventDefault };
}

function text(v: EditorView): string {
  return v.state.doc.textBetween(0, v.state.doc.content.size, '\n');
}

/** The names of the marks on the text node that holds `word`. */
function marksOn(v: EditorView, word: string): string[] {
  const found: string[][] = [];
  v.state.doc.descendants((node) => {
    if (node.isText && node.text?.includes(word)) found.push(node.marks.map((m) => m.type.name));
  });
  if (found.length === 0) throw new Error(`"${word}" is not in the document`);
  return found[0];
}

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
});

afterEach(() => {
  vi.runOnlyPendingTimers();
  view?.destroy();
  view = null;
  host?.remove();
  host = null;
  vi.useRealTimers();
  setTraceTyping(false);
  delete (window as any).webkit;
});

describe('inline word prediction (t-717a0bc5)', () => {
  // "a realisti": the paragraph starts at 0, its text runs 1-11, "realisti" is 3-11 and the caret is at its end, 11.
  it('case 1: a completion followed by compositionend stays out of the document, and the next letter completes the word', () => {
    const v = makeView([[schema.text('a realisti')]], 11);
    const node = textNodeIn(v, 0);
    const { event, preventDefault } = replacementEvent('realistic', range(node, 2, node, 10));

    handleReplacementBeforeInput(v, event);
    v.dom.dispatchEvent(new CompositionEvent('compositionend', { data: '' }));
    vi.runAllTimers();

    expect(preventDefault).toHaveBeenCalled();
    expect(text(v)).toBe('a realisti');
    v.dispatch(v.state.tr.insertText('c'));
    expect(text(v)).toBe('a realistic');
  });

  it('case 2: a completion with no compositionend (a pick from the completion list) is applied one task later, caret after it', () => {
    const v = makeView([[schema.text('a realisti')]], 11);
    const node = textNodeIn(v, 0);
    const { event, preventDefault } = replacementEvent('realistic', range(node, 2, node, 10));

    handleReplacementBeforeInput(v, event);
    expect(text(v)).toBe('a realisti');
    vi.runAllTimers();

    expect(preventDefault).toHaveBeenCalled();
    expect(text(v)).toBe('a realistic');
    expect(v.state.selection.empty).toBe(true);
    expect(v.state.selection.from).toBe(12);
  });

  it('case 3: a completion is not applied when the user typed before it was due', () => {
    const v = makeView([[schema.text('a realisti')]], 11);
    const node = textNodeIn(v, 0);
    const { event } = replacementEvent('realistic', range(node, 2, node, 10));

    handleReplacementBeforeInput(v, event);
    v.dispatch(v.state.tr.insertText('x'));
    vi.runAllTimers();

    expect(text(v)).toBe('a realistix');
  });

  // "a realisti" then "other": the first paragraph's text runs 1-11, the second's 13-18.
  it('case 3b: a completion is not applied when the document changed in another paragraph meanwhile, the caret unmoved', () => {
    const v = makeView([[schema.text('a realisti')], [schema.text('other')]], 11);
    const node = textNodeIn(v, 0);
    const { event } = replacementEvent('realistic', range(node, 2, node, 10));

    handleReplacementBeforeInput(v, event);
    v.dispatch(v.state.tr.insertText('x', 18));
    expect(v.state.selection.from).toBe(11);
    vi.runAllTimers();

    expect(v.state.doc.child(0).textContent).toBe('a realisti');
    expect(v.state.doc.child(1).textContent).toBe('otherx');
  });
});

describe('every other replacement (t-717a0bc5)', () => {
  // "a " then em("teh") then " more": "teh" is 3-6.
  it('case 4: an autocorrection of an emphasised word keeps the emphasis', () => {
    const v = makeView([[schema.text('a '), schema.text('teh', [schema.marks.em.create()]), schema.text(' more')]], 11);
    const node = textNodeIn(v, 0, 1);
    const { event, preventDefault } = replacementEvent('the', range(node, 0, node, 3));

    handleReplacementBeforeInput(v, event);

    expect(preventDefault).toHaveBeenCalled();
    expect(text(v)).toBe('a the more');
    expect(marksOn(v, 'the')).toEqual(['em']);
  });

  // "a teh more": "teh" is 3-6.
  it('case 4b: a replacement whose text WebKit put only in dataTransfer (data null) is applied', () => {
    const v = makeView([[schema.text('a teh more')]], 6);
    const node = textNodeIn(v, 0);
    const { event, preventDefault } = replacementEvent('the', range(node, 2, node, 5), 'dataTransfer');

    handleReplacementBeforeInput(v, event);

    expect(preventDefault).toHaveBeenCalled();
    expect(text(v)).toBe('a the more');
  });

  // "a teh": "teh" is 3-6 and the caret is at its end, 6.
  it('case 4c: a correction after a bold toggled at the caret stays plain, and the bold is kept for the next letter', () => {
    const v = makeView([[schema.text('a teh')]], 6);
    v.dispatch(v.state.tr.setStoredMarks([schema.marks.strong.create()]));
    const node = textNodeIn(v, 0);
    const { event } = replacementEvent('the', range(node, 2, node, 5));

    handleReplacementBeforeInput(v, event);

    expect(text(v)).toBe('a the');
    expect(marksOn(v, 'the')).toEqual([]);
    expect(v.state.selection.empty).toBe(true);
    expect(v.state.selection.from).toBe(6);
    v.dispatch(v.state.tr.insertText('!'));
    expect(text(v)).toBe('a the!');
    expect(marksOn(v, '!')).toEqual(['strong']);
  });

  it('case 5a: a target range spanning two paragraphs changes nothing', () => {
    const v = makeView([[schema.text('first')], [schema.text('second')]], 3);
    const before = v.state.doc;
    const { event, preventDefault } = replacementEvent('xyz', range(textNodeIn(v, 0), 2, textNodeIn(v, 1), 3));

    handleReplacementBeforeInput(v, event);
    vi.runAllTimers();

    expect(preventDefault).toHaveBeenCalled();
    expect(v.state.doc.eq(before)).toBe(true);
  });

  it('case 5b: a target range over DOM text that no longer matches the document changes nothing', () => {
    const v = makeView([[schema.text('a teh word')]], 6);
    const before = v.state.doc;
    const node = textNodeIn(v, 0);
    node.data = 'a xyz word'; // the DOM under the range now says something else than the document
    const dispatch = vi.spyOn(v, 'dispatch');
    const { event, preventDefault } = replacementEvent('the', range(node, 2, node, 5));

    handleReplacementBeforeInput(v, event);

    expect(preventDefault).toHaveBeenCalled();
    expect(dispatch).not.toHaveBeenCalled();
    expect(v.state.doc.eq(before)).toBe(true);
  });

  it('case 5c: a target range on a text node detached from the editor changes nothing, even where its old place resolves', () => {
    const v = makeView([[schema.text('a teh word')]], 6);
    const before = v.state.doc;
    const node = textNodeIn(v, 0);
    node.remove(); // the spelling underline's re-render replaced the node WebKit's range still points at
    // posAtDOM still gives the detached node its old place ("teh" at 3-6), where the document has the same text, so only the
    // check that the range lies inside the editor can refuse it.
    const posAtDOM = v.posAtDOM.bind(v);
    vi.spyOn(v, 'posAtDOM').mockImplementation((n: Node, offset: number, bias?: number) =>
      n === node ? 1 + offset : posAtDOM(n, offset, bias)
    );
    const dispatch = vi.spyOn(v, 'dispatch');
    const { event, preventDefault } = replacementEvent('the', range(node, 2, node, 5));

    expect(() => handleReplacementBeforeInput(v, event)).not.toThrow();

    expect(preventDefault).toHaveBeenCalled();
    expect(dispatch).not.toHaveBeenCalled();
    expect(v.state.doc.eq(before)).toBe(true);
  });

  it('case 5d: with no target range and a collapsed caret, nothing is replaced', () => {
    const v = makeView([[schema.text('a realisti')]], 11);
    const dispatch = vi.spyOn(v, 'dispatch');
    const { event, preventDefault } = replacementEvent('realistic', null);

    handleReplacementBeforeInput(v, event);
    vi.runAllTimers();

    expect(text(v)).toBe('a realisti');
    expect(preventDefault).toHaveBeenCalled();
    expect(dispatch).not.toHaveBeenCalled();
  });
});

describe('WebKit quote substitution (t-717a0bc5)', () => {
  // "say ": the text runs 1-5 and the caret is at its end, 5.
  it('a quote whose target range cannot be resolved is still inserted, at the caret', () => {
    const v = makeView([[schema.text('say ')]], 5);
    const node = textNodeIn(v, 0);
    vi.spyOn(v, 'posAtDOM').mockImplementation(() => {
      throw new RangeError('DOM position not inside the editor');
    });
    const { event, preventDefault } = replacementEvent('“', range(node, 4, node, 4));

    expect(() => handleReplacementBeforeInput(v, event)).not.toThrow();

    expect(preventDefault).toHaveBeenCalled();
    expect(text(v)).toBe('say “');
  });
});

describe('replacement diagnostics (t-717a0bc5, t-561c4083)', () => {
  it('with the trace on, logs the decision, the compositionend and the after-Tab input with positions only, never the words', () => {
    const post = vi.fn();
    (window as any).webkit = { messageHandlers: { errorHandler: { postMessage: post } } };
    setTraceTyping(true);
    const v = makeView([[schema.text('a Zyxquorbi')]], 12);
    const node = textNodeIn(v, 0);
    const { event } = replacementEvent('Zyxquorbit', range(node, 2, node, 11));

    logTabKeydown(v, new KeyboardEvent('keydown', { key: 'Tab' }));
    logAfterTabInput(v, event);
    handleReplacementBeforeInput(v, event);
    v.dom.dispatchEvent(new CompositionEvent('compositionend', { data: '' }));

    const messages = post.mock.calls.map((call) => String(call[0].message));
    expect(messages.some((m) => m.includes('tab keydown'))).toBe(true);
    expect(
      messages.some((m) => m.includes('type=insertReplacementText dataLen=10 ranges=[3-12]') && m.includes('after-tab'))
    ).toBe(true);
    expect(messages.some((m) => m.includes('decision kind=prediction-pending span=3-12'))).toBe(true);
    expect(messages.some((m) => m.includes('compositionend dataLen=0 predictionWaiting=true'))).toBe(true);
    expect(messages.some((m) => m.includes('decision kind=prediction-dropped'))).toBe(true);
    for (const message of messages) expect(message).not.toContain('Zyxquorbi');
  });

  // "a Zyxquorbi": the text runs 1-12, "Zyxquorbi" is 3-12 and the caret is at its end, 12. The whole word "Zyxquorbit" is
  // 10 letters, so once applied it spans 3-13.
  it('with the trace on, logs completion-applied for a held completion no compositionend followed, with the new span', () => {
    const post = vi.fn();
    (window as any).webkit = { messageHandlers: { errorHandler: { postMessage: post } } };
    setTraceTyping(true);
    const v = makeView([[schema.text('a Zyxquorbi')]], 12);
    const node = textNodeIn(v, 0);
    const { event } = replacementEvent('Zyxquorbit', range(node, 2, node, 11));

    handleReplacementBeforeInput(v, event);
    vi.runAllTimers();

    expect(text(v)).toBe('a Zyxquorbit');
    const messages = post.mock.calls.map((call) => String(call[0].message));
    expect(messages.some((m) => m.includes('decision kind=prediction-pending span=3-12'))).toBe(true);
    expect(messages.some((m) => m.includes('decision kind=completion-applied span=3-13'))).toBe(true);
    expect(messages.some((m) => m.includes('completion-stale'))).toBe(false);
    for (const message of messages) expect(message).not.toContain('Zyxquorbi');
  });

  it('with the trace on, logs completion-stale for a held completion when the user typed before it was due, with the held span', () => {
    const post = vi.fn();
    (window as any).webkit = { messageHandlers: { errorHandler: { postMessage: post } } };
    setTraceTyping(true);
    const v = makeView([[schema.text('a Zyxquorbi')]], 12);
    const node = textNodeIn(v, 0);
    const { event } = replacementEvent('Zyxquorbit', range(node, 2, node, 11));

    handleReplacementBeforeInput(v, event);
    v.dispatch(v.state.tr.insertText('x'));
    vi.runAllTimers();

    expect(text(v)).toBe('a Zyxquorbix');
    const messages = post.mock.calls.map((call) => String(call[0].message));
    expect(messages.some((m) => m.includes('decision kind=completion-stale span=3-12'))).toBe(true);
    expect(messages.some((m) => m.includes('completion-applied'))).toBe(false);
    for (const message of messages) expect(message).not.toContain('Zyxquorbi');
  });
});
