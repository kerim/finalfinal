// @vitest-environment jsdom
//
// Undo across a zoom, Markdown page (docs/architecture/unified-undo.md, "Undo across a zoom"; the Rich Text counterpart is
// web/milkdown/src/__tests__/zoom-carry-undo.test.ts). A drag made while zoomed leaves an undo entry whose saved copies are ZOOMED
// texts. Swift keeps the entries on top of the undo and the redo stack across a user zoom-out and hands their ids to the zoom-out's own
// `swapTransition` as an ARGUMENT (api-transition.ts). Inside that one turn the OUTGOING (zoomed) text is compared with each entry's saved
// copy BEFORE the replace, and a match is re-anchored to the INCOMING (whole-book) text right after it, before the typing replay.
//
// Pinned here, on the REAL page (main.ts imported into jsdom), with the break patch that turns each one red:
//   M1  a match: the undo entry's `postOpDoc` becomes the whole-book text, the entry is flagged `zoomCarried`, and the page refuses to
//       `setState` its ZOOMED checkpoint into the whole-book editor (`markdownStructuralSwap` answers `noEntry`).
//                                                 (BP-NoReanchor: drop the `reanchorUndoCarry` call in swapTransition)
//   M2  typing done BEFORE the transition is never baked into an anchor: the entry is dropped.
//                                                 (BP-MatchAfter: call `matchUndoCarry` after `setContent` instead of before it)
//   M3  typing recorded DURING the transition (replayed on top of the target) does not match either: the entry is dropped.
//   M4  a redo entry on top of the redo stack is carried the same way (`preOpDoc` becomes the whole-book text).
//   M5  the reply names what was carried; a swap that asks for no carry leaves the registry alone.
//   M6  `clearStructuralUndoRegistry(keep)` keeps exactly the named entries and resets the descriptor (Swift pushes it again after the swap).
//   H1 to H5  the page HOLDS Cmd-Z / Cmd-Shift-Z while a zoom out's carry is pending (`clearStructuralUndoRegistry(keep)` until Swift pushes
//       the descriptor again): the press is queued, not routed and not a text undo; it is routed afresh when the descriptor arrives.
//                                                 (BP-NoHold: in `liveRoutingParams` drop `|| carryHold`)

import { EditorView } from '@codemirror/view';
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import type { MarkdownSwapResult, MarkdownTransitionBeginResult } from '../api-transition';
import type { UndoRegistryEntry } from '../undo-coordinator';

type FF = {
  setContent: (md: string, options?: unknown) => void;
  resetForProjectSwitch: () => void;
  clearStructuralUndoRegistry: (keep?: readonly string[]) => void;
  beginTransition: () => MarkdownTransitionBeginResult;
  swapTransition: (
    token: number,
    options: {
      text: string;
      kind: 'in' | 'out';
      scrollToStart?: boolean;
      carryUndoOpId?: string;
      carryRedoOpId?: string;
    }
  ) => MarkdownSwapResult;
  beginStructuralOp: (opId: string) => boolean;
  finalizeStructuralOpPostOpDoc: (opId: string) => boolean;
  setUndoDescriptor: (descriptor: { undoTopOpId?: string; redoTopOpId?: string }) => void;
  markdownStructuralSwap: (opId: string, direction: 'undo' | 'redo') => { ok: boolean; reason?: string };
  requestUnifiedUndo: () => void;
};

const ff = (): FF => (window as unknown as { FinalFinal: FF }).FinalFinal;

let view: EditorView;
let contentChanged: ReturnType<typeof vi.fn>;
let resetUndoCoordinatorState: () => void;
let resetMarkdownTransitionForTests: () => void;
let getRegistry: () => Map<string, UndoRegistryEntry>;
let getUndoDescriptor: () => { undoTopOpId?: string; redoTopOpId?: string };
let getQueuedPressDirections: () => Array<'undo' | 'redo'>;
let isCarryHoldOn: () => boolean;
let structuralUndoRequested: ReturnType<typeof vi.fn>;

function currentView(): EditorView {
  const dom = document.querySelector('.cm-editor') as HTMLElement | null;
  const v = dom ? EditorView.findFromDOM(dom) : null;
  if (!v) throw new Error('no CodeMirror view mounted by main.ts');
  return v;
}

const docText = (): string => view.state.doc.toString();

function typeAfter(marker: string, text: string): void {
  const at = docText().indexOf(marker);
  if (at < 0) throw new Error(`marker not in document: ${marker}`);
  const pos = at + marker.length;
  view.dispatch(
    view.state.update({
      changes: { from: pos, insert: text },
      selection: { anchor: pos + text.length },
      userEvent: 'input.type',
    })
  );
}

// === The documents: chapter two is zoomed; its two paragraphs are dragged (swapped). ===

const anchor = (id: string): string => `<!-- @sid:${id} -->`;
const ID1 = '11111111-1111-1111-1111-111111111111';
const ID2 = '22222222-2222-2222-2222-222222222222';
const ID3 = '33333333-3333-3333-3333-333333333333';
const chapter1 = `${anchor(ID1)}# Chapter 1\n\nText of chapter 1.`;
const chapter3 = `${anchor(ID3)}# Chapter 3\n\nText of chapter 3.`;
const zoomedPre = `${anchor(ID2)}# Chapter 2\n\nFirst of chapter 2.\n\nSecond of chapter 2.`;
const zoomedPost = `${anchor(ID2)}# Chapter 2\n\nSecond of chapter 2.\n\nFirst of chapter 2.`;
const bookPost = [chapter1, zoomedPost, chapter3].join('\n\n');
const bookPre = [chapter1, zoomedPre, chapter3].join('\n\n');

const OP = 'aaaaaaaa-1111-2222-3333-444444444444';
const OTHER = 'bbbbbbbb-1111-2222-3333-444444444444';

function resetAll(): void {
  resetUndoCoordinatorState();
  resetMarkdownTransitionForTests();
  ff().clearStructuralUndoRegistry();
  ff().resetForProjectSwitch();
}

/** The zoomed editor after the drag, recorded the way the old body records it: the entry is opened, the zoomed text pushed, the post-op
 * copy captured, and Swift's descriptor names the entry. */
function zoomedAfterDrag(): void {
  resetAll();
  ff().setContent(zoomedPre);
  ff().resetForProjectSwitch();
  view = currentView();
  vi.advanceTimersByTime(200);
  expect(ff().beginStructuralOp(OP), 'PREMISE: the entry opened').toBe(true);
  ff().setContent(zoomedPost);
  expect(ff().finalizeStructuralOpPostOpDoc(OP), 'PREMISE: the post-op copy was recorded').toBe(true);
  ff().setUndoDescriptor({ undoTopOpId: OP });
  vi.advanceTimersByTime(200);
  contentChanged.mockClear();
  expect(docText() === zoomedPost, 'PREMISE: the dragged chapter is on the screen').toBe(true);
}

function zoomOut(text: string, carry: { undo?: string; redo?: string }): MarkdownSwapResult {
  const began = ff().beginTransition();
  if (!began.ok) throw new Error(`begin refused: ${began.reason}`);
  return ff().swapTransition(began.token, {
    text,
    kind: 'out',
    scrollToStart: false,
    ...(carry.undo !== undefined ? { carryUndoOpId: carry.undo } : {}),
    ...(carry.redo !== undefined ? { carryRedoOpId: carry.redo } : {}),
  });
}

beforeAll(async () => {
  if (typeof Range !== 'undefined' && !Range.prototype.getBoundingClientRect) {
    Range.prototype.getBoundingClientRect = function (this: Range): DOMRect {
      return { x: 0, y: 0, width: 0, height: 0, top: 0, left: 0, right: 0, bottom: 0, toJSON: () => ({}) } as DOMRect;
    };
  }
  if (typeof Range !== 'undefined' && !Range.prototype.getClientRects) {
    Range.prototype.getClientRects = function (this: Range): DOMRectList {
      return { length: 0, item: () => null, [Symbol.iterator]: function* () {} } as unknown as DOMRectList;
    };
  }
  contentChanged = vi.fn();
  structuralUndoRequested = vi.fn();
  (window as any).webkit = {
    messageHandlers: {
      contentChanged: { postMessage: contentChanged },
      sectionChanged: { postMessage: vi.fn() },
      historyEdited: { postMessage: vi.fn() },
      paintComplete: { postMessage: vi.fn() },
      errorHandler: { postMessage: vi.fn() },
      structuralUndoRequested: { postMessage: structuralUndoRequested },
      structuralRedoRequested: { postMessage: vi.fn() },
      undoQueueDropped: { postMessage: vi.fn() },
      undoHeldPressSettled: { postMessage: vi.fn() },
    },
  };
  const root = document.createElement('div');
  root.id = 'editor';
  document.body.appendChild(root);
  await import('../main');
  ({ resetUndoCoordinatorState, getRegistry, getUndoDescriptor, getQueuedPressDirections, isCarryHoldOn } =
    await import('../undo-coordinator'));
  ({ resetMarkdownTransitionForTests } = await import('../api-transition'));
});

afterAll(() => {
  delete (window as any).webkit;
  document.body.innerHTML = '';
});

beforeEach(() => {
  vi.useFakeTimers();
  structuralUndoRequested.mockClear();
  view = currentView();
});

afterEach(() => {
  resetMarkdownTransitionForTests();
  resetUndoCoordinatorState();
  vi.useRealTimers();
});

beforeEach(() => {
  vi.useFakeTimers();
  structuralUndoRequested.mockClear();
  view = currentView();
});

afterEach(() => {
  resetMarkdownTransitionForTests();
  resetUndoCoordinatorState();
  vi.useRealTimers();
});

describe('the zoom-out swap carries the entry on top of the undo stack', () => {
  it('M1: a match re-anchors postOpDoc to the whole book, flags the entry, and the page never swaps its zoomed checkpoint in', () => {
    zoomedAfterDrag();
    const result = zoomOut(bookPost, { undo: OP });
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.carried).toEqual({ undo: true, redo: false });
    expect(docText()).toBe(bookPost);
    const entry = getRegistry().get(OP);
    expect(entry).toBeDefined();
    if (!entry) return;
    expect(entry.postOpDoc.toString()).toBe(bookPost);
    expect(entry.zoomCarried).toBe(true);
    // The swap-back of the zoomed checkpoint is refused: the whole book stays on screen.
    const swap = ff().markdownStructuralSwap(OP, 'undo');
    expect(swap.ok).toBe(false);
    expect(swap.reason).toBe('noEntry');
    expect(docText()).toBe(bookPost);
  });

  it('M2: typing done before the transition is never baked into an anchor: the entry is dropped', () => {
    zoomedAfterDrag();
    typeAfter('First of chapter 2.', ' typed');
    // Swift writes the typing through the queue and assembles the target from the rows: the target holds it.
    const typedBook = [chapter1, zoomedPost.replace('First of chapter 2.', 'First of chapter 2. typed'), chapter3].join(
      '\n\n'
    );
    const result = zoomOut(typedBook, { undo: OP });
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.carried).toEqual({ undo: false, redo: false });
    expect(getRegistry().has(OP)).toBe(false);
    expect(docText()).toContain('First of chapter 2. typed');
  });

  it('M3: typing recorded during the transition does not match either and is not baked into the anchor', () => {
    zoomedAfterDrag();
    const began = ff().beginTransition();
    if (!began.ok) throw new Error(`begin refused: ${began.reason}`);
    typeAfter('First of chapter 2.', ' during');
    const result = ff().swapTransition(began.token, {
      text: bookPost,
      kind: 'out',
      scrollToStart: false,
      carryUndoOpId: OP,
    });
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.replayed).toBeGreaterThan(0);
    expect(result.carried).toEqual({ undo: false, redo: false });
    expect(getRegistry().has(OP)).toBe(false);
    expect(docText()).toContain('First of chapter 2. during');
  });
});

describe('the zoom-out swap carries the entry on top of the redo stack', () => {
  it('M4: preOpDoc becomes the whole-book text and the entry is flagged', () => {
    zoomedAfterDrag();
    // The drag was undone while zoomed: the zoomed pre-drag chapter is on screen, the entry is on the redo stack.
    ff().setContent(zoomedPre);
    vi.advanceTimersByTime(200);
    ff().setUndoDescriptor({ redoTopOpId: OP });
    const result = zoomOut(bookPre, { redo: OP });
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.carried).toEqual({ undo: false, redo: true });
    const entry = getRegistry().get(OP);
    expect(entry?.preOpDoc.toString()).toBe(bookPre);
    expect(entry?.zoomCarried).toBe(true);
  });
});

describe('what the swap does not touch, and what the prune clear keeps', () => {
  it('M5: a swap that asks for no carry leaves the registry alone and has no `carried` in its reply', () => {
    zoomedAfterDrag();
    const result = zoomOut(bookPost, {});
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.carried).toBeUndefined();
    expect(getRegistry().has(OP)).toBe(true);
    expect(getRegistry().get(OP)?.zoomCarried).toBeUndefined();
  });

  it('M6: the prune clear keeps the named entries and resets the descriptor (a Cmd-Z during the zoom out is a text undo)', () => {
    zoomedAfterDrag();
    const entry = getRegistry().get(OP);
    if (!entry) throw new Error('PREMISE: the entry is registered');
    getRegistry().set(OTHER, entry);
    ff().setUndoDescriptor({ undoTopOpId: OP, redoTopOpId: OTHER });
    ff().clearStructuralUndoRegistry([OP]);
    expect([...getRegistry().keys()]).toEqual([OP]);
    expect(getUndoDescriptor(), 'reset: Swift pushes it again once the swap has re-anchored').toEqual({});
    ff().clearStructuralUndoRegistry();
    expect(getRegistry().size).toBe(0);
    expect(getUndoDescriptor()).toEqual({});
  });
});

describe('the page holds Cmd-Z and Cmd-Shift-Z while a zoom-out carry is pending', () => {
  it('H1: a press during the carry is held, and after the descriptor is pushed it is routed to the structural undo, once, as a held press', () => {
    zoomedAfterDrag();
    ff().clearStructuralUndoRegistry([OP]); // Swift's carry begins: the page prunes its registry and resets the descriptor
    expect(isCarryHoldOn()).toBe(true);
    ff().requestUnifiedUndo();
    expect(getQueuedPressDirections()).toEqual(['undo']);
    expect(structuralUndoRequested, 'nothing is asked of Swift while the carry is pending').not.toHaveBeenCalled();
    const textBefore = docText();

    const swap = zoomOut(bookPost, { undo: OP });
    expect(swap.ok && swap.carried).toEqual({ undo: true, redo: false });
    expect(getQueuedPressDirections(), 'the swap alone does not release the press').toEqual(['undo']);
    expect(docText(), 'no text undo ran').toBe(bookPost);
    expect(textBefore).toBe(zoomedPost);

    ff().setUndoDescriptor({ undoTopOpId: OP }); // Swift's push, at the end of `settleZoomOutCarry`
    expect(isCarryHoldOn()).toBe(false);
    expect(getQueuedPressDirections()).toEqual([]);
    expect(structuralUndoRequested.mock.calls).toEqual([[{ opId: OP, held: true }]]);
  });

  it('H2: typing in the window drops the entry; the held press then routes as a text undo of that typing', () => {
    zoomedAfterDrag();
    ff().clearStructuralUndoRegistry([OP]);
    ff().requestUnifiedUndo();
    expect(getQueuedPressDirections()).toEqual(['undo']);
    // The typing is done inside the transition (recorded, replayed on top of the target): it is what the text undo must take back.
    const began = ff().beginTransition();
    if (!began.ok) throw new Error(`begin refused: ${began.reason}`);
    typeAfter('First of chapter 2.', ' during');
    const swap = ff().swapTransition(began.token, {
      text: bookPost,
      kind: 'out',
      scrollToStart: false,
      carryUndoOpId: OP,
    });
    expect(swap.ok && swap.carried).toEqual({ undo: false, redo: false });
    expect(docText()).toContain('First of chapter 2. during');

    ff().setUndoDescriptor({}); // Swift removed the entry the page did not carry
    expect(getQueuedPressDirections()).toEqual([]);
    expect(structuralUndoRequested, 'no structural undo for an entry that is gone').not.toHaveBeenCalled();
    expect(docText(), 'the press ran as a plain text undo of the newest typing').not.toContain(
      'First of chapter 2. during'
    );
  });

  it('H3: an abandoned zoom out still pushes the descriptor, and the held press then routes against the entry as it was', () => {
    zoomedAfterDrag();
    ff().clearStructuralUndoRegistry([OP]);
    ff().requestUnifiedUndo();
    // No swap happened: the editor is still zoomed and the entry still holds its zoomed anchors, which still match.
    ff().setUndoDescriptor({ undoTopOpId: OP });
    expect(structuralUndoRequested.mock.calls).toEqual([[{ opId: OP, held: true }]]);
  });

  it('H4: a barrier clear ends the hold and forgets the held presses: no request, no text undo', () => {
    zoomedAfterDrag();
    const textBefore = docText();
    ff().clearStructuralUndoRegistry([OP]);
    ff().requestUnifiedUndo();
    ff().clearStructuralUndoRegistry();
    expect(isCarryHoldOn()).toBe(false);
    expect(getQueuedPressDirections()).toEqual([]);
    expect(structuralUndoRequested).not.toHaveBeenCalled();
    expect(docText()).toBe(textBefore);
  });

  it('H5: the 30 s safety net ends a hold Swift never ended, and routes the held press', () => {
    zoomedAfterDrag();
    ff().clearStructuralUndoRegistry([OP]);
    ff().requestUnifiedUndo();
    expect(getQueuedPressDirections()).toEqual(['undo']);
    vi.advanceTimersByTime(29_000);
    expect(isCarryHoldOn(), 'still held before the net').toBe(true);
    vi.advanceTimersByTime(2_000);
    expect(isCarryHoldOn()).toBe(false);
    expect(getQueuedPressDirections()).toEqual([]);
  });
});
