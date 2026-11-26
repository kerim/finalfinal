// @vitest-environment jsdom
//
// Undo across a zoom (docs/architecture/unified-undo.md, "Undo across a zoom"): a drag made while zoomed leaves an undo entry whose
// saved copies are ZOOMED documents. Leaving the zoom used to wipe the timeline; now Swift keeps the entries on top of the undo and the
// redo stack (`carryAcrossZoomOut`) and the zoom-out's own swap (`swapTransition`, api-transition.ts) is handed their ids as an ARGUMENT.
// Inside that one turn the OUTGOING (zoomed) document is compared with each entry's saved copy BEFORE the replace, and a match is
// re-anchored to the INCOMING (whole-book) document right after it, before the typing replay. Nothing is remembered between calls.
//
// What these tests pin, with the break patch that must turn each one red:
//   C1  a match: the undo entry's `postOpDoc` becomes the incoming whole-book document, the entry is flagged `zoomCarried`, the live
//       routing then matches it, and the swap holds NO usable saved state (`noCheckpoint`): the zoomed checkpoint is never swapped into
//       the whole-book editor.                    (BP-NoReanchor: drop the `reanchorUndoCarry` call in swapTransition)
//   C2  typing done BEFORE the transition is never baked into an anchor: the entry is dropped.
//                                                 (BP-MatchAfter: call `matchUndoCarry` after the replace instead of before it)
//   C3  typing recorded DURING the transition (replayed on top of the target) does not make the entry match either; it is dropped.
//   C4  a redo entry on top of the redo stack is carried the same way: `preOpDoc` becomes the incoming document, `redoCheckpoint` is dropped.
//   C5  the reply names what was carried (Swift removes from its timeline what the page did not carry).
//   C6  a swap that asks for no carry (any other transition) leaves the registry alone.
//   C7  a failure after the replace (the transition's own put-back) restores the registry too.
//   C8  `clearStructuralUndoRegistry(keep)` keeps exactly the named entries and resets the descriptor (Swift pushes it again after the swap).
//   K1  `performStructuralSwap(opId, dir, true)` reads the scroll position BEFORE the swap and puts it back, instead of scrolling the caret
//       into view. The model's swap throws the scroll to the top, so deleting the restore lines turns it red (it was captured after the swap
//       before this test could see it).
//   H1 to H5  the page HOLDS Cmd-Z / Cmd-Shift-Z while a zoom out's carry is pending (`clearStructuralUndoRegistry(keep)` until Swift pushes
//       the descriptor again): the press is queued, not routed and not a text undo; it is routed afresh when the descriptor arrives.
//   C9  after the first undo and redo (Swift re-anchors twice) the entry takes the ordinary swap and its redo checkpoint is used.
//
// The harness (editor-first-harness.ts) is the real thing: a real Milkdown editor with the block-id, block-sync and history plugins,
// `view.dispatch` wired through the production `runUndoTrackedDispatch`. Swift's side of the conversation is played by the test.

import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { setContentWithBlockIds } from '../api-content';
import { type StructuralSwapPayload, structuralSwapEditorFirst } from '../api-structural-swap';
import { beginTransition, setTestAfterTransitionReplaceHook, swapTransition } from '../api-transition';
import {
  beginStructuralOp,
  clearStructuralUndoRegistry,
  entryCheckpointFor,
  finalizeStructuralOpPostOpDoc,
  getQueuedPressDirections,
  getRegistry,
  getUndoDescriptor,
  handleUnifiedUndoKeydown,
  isCarryHoldOn,
  liveDocMatchesSavedCopy,
  performStructuralSwap,
  resetUndoCoordinatorState,
  setUndoDescriptor,
} from '../undo-coordinator';
import {
  heading,
  keyZ,
  load,
  makeEditor,
  markdownOf,
  para,
  type Spec,
  typeInto,
  waitForRAF,
} from './editor-first-harness';
import { takePendingAsReport } from './pending-for-test';

const OP = 'aaaaaaaa-1111-2222-3333-444444444444';
const OTHER = 'bbbbbbbb-1111-2222-3333-444444444444';

// Chapter two, zoomed: its section "Two A" is dragged below "Two B".
const ZOOMED_PRE: Spec[] = [
  heading('h2', 1, 'Chapter Two'),
  heading('a', 2, 'Two A'),
  para('pa', 'A body.'),
  heading('b', 2, 'Two B'),
  para('pb', 'B body.'),
];
const ZOOMED_POST: Spec[] = [
  heading('h2', 1, 'Chapter Two'),
  heading('b', 2, 'Two B'),
  para('pb', 'B body.'),
  heading('a', 2, 'Two A'),
  para('pa', 'A body.'),
];
const CHAPTER_ONE: Spec[] = [heading('h1', 1, 'Chapter One'), para('p1', 'First paragraph.')];
const CHAPTER_THREE: Spec[] = [heading('h3', 1, 'Chapter Three'), para('p3', 'Third paragraph.')];
const BOOK_POST = [...CHAPTER_ONE, ...ZOOMED_POST, ...CHAPTER_THREE];
const BOOK_PRE = [...CHAPTER_ONE, ...ZOOMED_PRE, ...CHAPTER_THREE];

const namesOf = (specs: Spec[]) => specs.map((s) => s.name);

function payloadOf(specs: Spec[]): StructuralSwapPayload {
  return {
    blockIds: namesOf(specs),
    expectedBlocks: specs.map((s) => ({
      blockType: s.md.startsWith('#') ? 'heading' : 'paragraph',
      nonEmpty: true,
    })),
    managedBlockIds: [],
  };
}

/** A zoomed editor in which the drag of "Two A" has been recorded the way the old body records it: the entry is opened, the zoomed
 * chapter is pushed, the post-op copy is captured, and Swift's descriptor names the entry. */
async function zoomedEditorAfterDrag() {
  const made = await makeEditor();
  await load(ZOOMED_PRE);
  expect(beginStructuralOp(OP)).toBe(true);
  setContentWithBlockIds(markdownOf(ZOOMED_POST), namesOf(ZOOMED_POST), { zoomMode: true });
  await waitForRAF();
  takePendingAsReport();
  expect(finalizeStructuralOpPostOpDoc(OP)).toBe(true);
  setUndoDescriptor({ undoTopOpId: OP });
  return made;
}

/** The zoom out the way Swift drives it: begin, then ONE swap of the whole book, with the carry ids as an argument. */
function zoomOut(carry: { undo?: string; redo?: string }, book: Spec[] = BOOK_POST) {
  const began = beginTransition();
  if (!began.ok) throw new Error(`beginTransition refused: ${began.reason}`);
  return swapTransition(began.token, {
    markdown: markdownOf(book),
    blockIds: namesOf(book),
    zoomMode: false,
    scrollToStart: false,
    ...(carry.undo !== undefined ? { carryUndoOpId: carry.undo } : {}),
    ...(carry.redo !== undefined ? { carryRedoOpId: carry.redo } : {}),
  });
}

afterEach(() => {
  setTestAfterTransitionReplaceHook(null);
  vi.restoreAllMocks();
  vi.useRealTimers();
  resetUndoCoordinatorState(); // the carry hold and the held presses are module state
});

describe('the zoom-out swap carries the entry on top of the undo stack', () => {
  it('C1: a match re-anchors the undo entry to the whole-book document and leaves it with no usable saved state', async () => {
    const { view } = await zoomedEditorAfterDrag();
    const zoomedCheckpoint = getRegistry().get(OP)?.checkpoint;
    const result = zoomOut({ undo: OP });
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.carried).toEqual({ undo: true, redo: false });

    const entry = getRegistry().get(OP);
    expect(entry, 'the entry is still in the registry').toBeDefined();
    if (!entry) return;
    // The equality anchor is the document the editor really shows now: the whole book, not the zoomed chapter.
    expect(entry.postOpDoc.eq(view.state.doc)).toBe(true);
    expect(entry.postOpDoc.childCount).toBe(BOOK_POST.length);
    expect(entry.zoomCarried).toBe(true);
    // Routing: Cmd-Z on the whole book is a structural undo again (the live document equals the saved copy).
    expect(liveDocMatchesSavedCopy(view, entry, 'undo')).toBe(true);
    // The checkpoint is a ZOOMED state: it is never offered, never swapped into the whole-book editor.
    expect(zoomedCheckpoint).toBeDefined();
    expect(entryCheckpointFor(entry, 'undo')).toBeUndefined();
    expect(performStructuralSwap(OP, 'undo')).toBe(false);
    expect(view.state.doc.childCount, 'the whole book is still on screen').toBe(BOOK_POST.length);
    // The slow undo's editor call answers `noCheckpoint`: nothing swapped, so Swift puts the snapshot's document in itself.
    const swap = structuralSwapEditorFirst(OP, 'undo', payloadOf(BOOK_PRE));
    expect(swap.ok).toBe(false);
    expect(swap.reason).toBe('noCheckpoint');
    expect(view.state.doc.childCount).toBe(BOOK_POST.length);
  });

  it('C2: typing done before the transition is never baked into an anchor: the entry is dropped', async () => {
    const { view } = await zoomedEditorAfterDrag();
    typeInto(view, 'B body', ' typed');
    // Swift writes the typing through the queue and assembles the target from the rows: the target holds it.
    const typedBook = BOOK_POST.map((spec) => (spec.name === 'pb' ? para('pb', 'B body. typed') : spec));
    const result = zoomOut({ undo: OP }, typedBook);
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.carried).toEqual({ undo: false, redo: false });
    expect(getRegistry().has(OP), 'the dropped entry leaves the registry').toBe(false);
    // The typing itself is carried across by the swap as usual (it is on the whole book).
    expect(view.state.doc.textContent).toContain('B body. typed');
  });

  it('C3: typing recorded during the transition does not match either and is not baked into the anchor', async () => {
    const { view } = await zoomedEditorAfterDrag();
    const began = beginTransition();
    if (!began.ok) throw new Error(`beginTransition refused: ${began.reason}`);
    typeInto(view, 'A body', ' during'); // recorded by the collector, replayed on top of the target
    const result = swapTransition(began.token, {
      markdown: markdownOf(BOOK_POST),
      blockIds: namesOf(BOOK_POST),
      zoomMode: false,
      scrollToStart: false,
      carryUndoOpId: OP,
    });
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.replayed).toBeGreaterThan(0);
    expect(result.carried).toEqual({ undo: false, redo: false });
    expect(getRegistry().has(OP)).toBe(false);
    expect(view.state.doc.textContent).toContain('A body. during');
  });
});

describe('the zoom-out swap carries the entry on top of the redo stack', () => {
  it('C4: preOpDoc becomes the whole-book document and the zoomed redo checkpoint is dropped', async () => {
    const { view } = await zoomedEditorAfterDrag();
    // The drag was undone while zoomed: the zoomed pre-drag chapter is on screen, the entry is on the redo stack.
    setContentWithBlockIds(markdownOf(ZOOMED_PRE), namesOf(ZOOMED_PRE), { zoomMode: true });
    await waitForRAF();
    takePendingAsReport();
    const before = getRegistry().get(OP);
    expect(before).toBeDefined();
    if (!before) return;
    getRegistry().set(OP, { ...before, redoCheckpoint: view.state, undone: true });
    setUndoDescriptor({ redoTopOpId: OP });
    expect(
      liveDocMatchesSavedCopy(view, getRegistry().get(OP) ?? before, 'redo'),
      'PREMISE: the redo routes while zoomed'
    ).toBe(true);

    const result = zoomOut({ redo: OP }, BOOK_PRE);
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.carried).toEqual({ undo: false, redo: true });
    const entry = getRegistry().get(OP);
    expect(entry?.preOpDoc.eq(view.state.doc)).toBe(true);
    expect(entry?.preOpDoc.childCount).toBe(BOOK_PRE.length);
    expect(entry?.redoCheckpoint, 'a zoomed redo state is never kept').toBeUndefined();
    expect(entry?.zoomCarried).toBe(true);
    expect(entry && liveDocMatchesSavedCopy(view, entry, 'redo')).toBe(true);
  });
});

describe('what the swap does not touch, and what a failure puts back', () => {
  it('C5/C6: a swap that asks for no carry leaves the registry alone and has no `carried` in its reply', async () => {
    await zoomedEditorAfterDrag();
    const result = zoomOut({});
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.carried).toBeUndefined();
    // Not pruned and not flagged (the automatic advancement of a saved copy across a push is the routine one, and is not the carry).
    expect(getRegistry().has(OP)).toBe(true);
    expect(getRegistry().get(OP)?.zoomCarried).toBeUndefined();
  });

  it('C7: a failure after the replace puts the registry back with the document', async () => {
    await zoomedEditorAfterDrag();
    const entryBefore = getRegistry().get(OP);
    setTestAfterTransitionReplaceHook(() => {
      throw new Error('injected failure after the replace');
    });
    const result = zoomOut({ undo: OP });
    expect(result.ok).toBe(false);
    // The document is the zoomed chapter again, so the entry is exactly as it was: still zoomed anchors, not flagged.
    expect(getRegistry().get(OP)).toBe(entryBefore);
    expect(getRegistry().get(OP)?.zoomCarried).toBeUndefined();
  });

  it('C8: the prune clear keeps the named entries and resets the descriptor (a Cmd-Z during the zoom out is a text undo)', async () => {
    await zoomedEditorAfterDrag();
    const entry = getRegistry().get(OP);
    expect(entry).toBeDefined();
    if (!entry) return;
    getRegistry().set(OTHER, entry);
    setUndoDescriptor({ undoTopOpId: OP, redoTopOpId: OTHER });
    clearStructuralUndoRegistry([OP]);
    expect([...getRegistry().keys()]).toEqual([OP]);
    expect(getUndoDescriptor(), 'reset: Swift pushes it again once the swap has re-anchored').toEqual({});
    clearStructuralUndoRegistry();
    expect(getRegistry().size).toBe(0);
    expect(getUndoDescriptor()).toEqual({});
  });
});

describe('an undo made while zoomed keeps the scroll position', () => {
  /** A scroll model in which putting a saved state in (`view.updateState`, what the swap does) throws the scroll back to the top, as the
   * browser's layout does when the document is replaced. `window.scrollTo` and `view.dom.scrollTop` move the model, so a test sees whether
   * the position was put back. Without the model's reset the old test could not fail: nothing in jsdom ever moves a scroll position. */
  function modelScroll(view: EditorView) {
    const position = { x: 0, y: 340, domTop: 120 };
    const scrollTo = vi.fn((options?: ScrollToOptions | number) => {
      if (typeof options === 'object' && options.top !== undefined) position.y = options.top;
    });
    vi.spyOn(window, 'scrollTo').mockImplementation(scrollTo as unknown as typeof window.scrollTo);
    Object.defineProperty(window, 'scrollX', { configurable: true, get: () => position.x });
    Object.defineProperty(window, 'scrollY', { configurable: true, get: () => position.y });
    Object.defineProperty(view.dom, 'scrollTop', {
      configurable: true,
      get: () => position.domTop,
      set: (value: number) => {
        position.domTop = value;
      },
    });
    const updateState = view.updateState.bind(view);
    view.updateState = (state) => {
      updateState(state);
      position.y = 0;
      position.domTop = 0;
    };
    return { position, scrollTo };
  }

  // Break patch BP-NoKeepScroll: delete the two lines after `view.dispatch(view.state.tr);` in `performStructuralSwap` (the `scrollTo` and
  // the `scrollTop` restore). Predicted failure: `expected 0 to be 340` (the swap threw the position to the top and nothing put it back).
  it('K1: with keepScroll the position the swap threw away is put back, not the caret scrolled into view', async () => {
    const { view } = await zoomedEditorAfterDrag();
    const { position } = modelScroll(view);
    expect(performStructuralSwap(OP, 'undo', true)).toBe(true);
    expect(position.y).toBe(340);
    expect(position.domTop).toBe(120);
  });

  it('K1b: without it the swap scrolls the caret into view exactly as before (no scroll is restored)', async () => {
    const { view } = await zoomedEditorAfterDrag();
    const { position, scrollTo } = modelScroll(view);
    expect(performStructuralSwap(OP, 'undo')).toBe(true);
    expect(scrollTo).not.toHaveBeenCalled();
    expect(position.y, 'the model: the swap alone leaves the top').toBe(0);
  });
});

describe('after the first undo and redo the entry is a normal one again', () => {
  // The Swift side re-anchors a carried entry after its undo (`beginStructuralOp` + `finalizeStructuralOpPostOpDoc`) and after its redo
  // (`finalizeStructuralOpPostOpDoc`), on the two roads that swap no saved state (`noCheckpoint`, and the old body). From the second undo on
  // the entry takes the ordinary swap, and the redo checkpoint that undo captures survives (nothing re-anchors it again).
  it('C9: undo, redo, undo, redo: the second undo swaps the saved state in and its redo checkpoint is used by the second redo', async () => {
    const { view } = await zoomedEditorAfterDrag();
    const swap = zoomOut({ undo: OP });
    expect(swap.ok).toBe(true);
    // First undo (the whole replace from the snapshot), then Swift's re-anchor after it.
    setContentWithBlockIds(markdownOf(BOOK_PRE), namesOf(BOOK_PRE));
    await waitForRAF();
    takePendingAsReport();
    expect(beginStructuralOp(OP) && finalizeStructuralOpPostOpDoc(OP)).toBe(true);
    // First redo (the whole replace from the redo snapshot), then Swift's re-anchor after it.
    setContentWithBlockIds(markdownOf(BOOK_POST), namesOf(BOOK_POST));
    await waitForRAF();
    takePendingAsReport();
    expect(finalizeStructuralOpPostOpDoc(OP)).toBe(true);
    const normal = getRegistry().get(OP);
    expect(normal?.zoomCarried, 'the re-anchor made it a normal entry').toBeUndefined();
    expect(normal && liveDocMatchesSavedCopy(view, normal, 'undo')).toBe(true);

    // Second undo: the ordinary swap, which captures the redo checkpoint.
    expect(performStructuralSwap(OP, 'undo')).toBe(true);
    expect(view.state.doc.childCount).toBe(BOOK_PRE.length);
    expect(getRegistry().get(OP)?.redoCheckpoint, 'the second undo captured the redo checkpoint').toBeDefined();
    // Second redo: the ordinary swap again, from that checkpoint.
    expect(performStructuralSwap(OP, 'redo')).toBe(true);
    expect(view.state.doc.eq(getRegistry().get(OP)?.postOpDoc ?? view.state.doc)).toBe(true);
    expect(view.state.doc.childCount).toBe(BOOK_POST.length);
  });
});

describe('the page holds Cmd-Z and Cmd-Shift-Z while a zoom-out carry is pending', () => {
  const requestsOf = (posted: Array<{ handler: string; body: unknown }>, handler: string) =>
    posted.filter((p) => p.handler === handler).map((p) => p.body);

  // Break patch BP-NoHold: in `liveRoutingParams` drop `|| carryHold` (the press then routes against the zoomed anchors and a structural
  // request leaves during the zoom out). Predicted failure: `expected [ { opId: ... } ] to have a length of 0`.
  it('H1: a press during the carry is held, and after the descriptor is pushed it is routed to the structural undo, once, as a held press', async () => {
    const { view, posted } = await zoomedEditorAfterDrag();
    clearStructuralUndoRegistry([OP]); // Swift's carry begins: the page prunes its registry and resets the descriptor
    expect(isCarryHoldOn()).toBe(true);

    expect(handleUnifiedUndoKeydown(keyZ(false), view, 'undo'), 'the press is consumed (no text undo)').toBe(true);
    expect(getQueuedPressDirections()).toEqual(['undo']);
    expect(
      requestsOf(posted, 'structuralUndoRequested'),
      'nothing is asked of Swift while the carry is pending'
    ).toHaveLength(0);

    const swap = zoomOut({ undo: OP });
    expect(swap.ok && swap.carried).toEqual({ undo: true, redo: false });
    expect(getQueuedPressDirections(), 'the swap alone does not release the press').toEqual(['undo']);

    setUndoDescriptor({ undoTopOpId: OP }); // Swift's push, at the end of `settleZoomOutCarry`
    expect(isCarryHoldOn()).toBe(false);
    expect(getQueuedPressDirections()).toEqual([]);
    expect(requestsOf(posted, 'structuralUndoRequested')).toEqual([{ opId: OP, held: true }]);
  });

  it('H2: typing in the window drops the entry; the held press then routes as a text undo of that typing', async () => {
    const { view, posted } = await zoomedEditorAfterDrag();
    clearStructuralUndoRegistry([OP]);
    typeInto(view, 'B body', ' typed');
    expect(handleUnifiedUndoKeydown(keyZ(false), view, 'undo')).toBe(true);
    expect(getQueuedPressDirections()).toEqual(['undo']);
    const typedBook = BOOK_POST.map((spec) => (spec.name === 'pb' ? para('pb', 'B body. typed') : spec));
    const swap = zoomOut({ undo: OP }, typedBook);
    expect(swap.ok && swap.carried).toEqual({ undo: false, redo: false });
    expect(view.state.doc.textContent).toContain('B body. typed');

    setUndoDescriptor({}); // Swift removed the entry the page did not carry
    expect(getQueuedPressDirections()).toEqual([]);
    expect(requestsOf(posted, 'structuralUndoRequested'), 'no structural undo for an entry that is gone').toHaveLength(
      0
    );
    expect(view.state.doc.textContent, 'the press ran as a plain text undo of the newest typing').not.toContain(
      'B body. typed'
    );
  });

  it('H3: an abandoned zoom out still pushes the descriptor, and the held press then routes against the entry as it was', async () => {
    const { view, posted } = await zoomedEditorAfterDrag();
    clearStructuralUndoRegistry([OP]);
    expect(handleUnifiedUndoKeydown(keyZ(false), view, 'undo')).toBe(true);
    // No swap happened: the editor is still zoomed and the entry still holds its zoomed anchors, which still match.
    setUndoDescriptor({ undoTopOpId: OP });
    expect(requestsOf(posted, 'structuralUndoRequested')).toEqual([{ opId: OP, held: true }]);
  });

  it('H4: a barrier clear ends the hold and forgets the held presses: no request, no text undo', async () => {
    const { view, posted } = await zoomedEditorAfterDrag();
    const textBefore = view.state.doc.textContent;
    clearStructuralUndoRegistry([OP]);
    expect(handleUnifiedUndoKeydown(keyZ(false), view, 'undo')).toBe(true);
    clearStructuralUndoRegistry();
    expect(isCarryHoldOn()).toBe(false);
    expect(getQueuedPressDirections()).toEqual([]);
    expect(requestsOf(posted, 'structuralUndoRequested')).toHaveLength(0);
    expect(view.state.doc.textContent).toBe(textBefore);
  });

  it('H5: the 30 s safety net ends a hold Swift never ended, and routes the held press', async () => {
    const { view } = await zoomedEditorAfterDrag();
    vi.useFakeTimers();
    clearStructuralUndoRegistry([OP]);
    expect(handleUnifiedUndoKeydown(keyZ(true), view, 'redo')).toBe(true);
    expect(getQueuedPressDirections()).toEqual(['redo']);
    vi.advanceTimersByTime(29_000);
    expect(isCarryHoldOn(), 'still held before the net').toBe(true);
    vi.advanceTimersByTime(2_000);
    expect(isCarryHoldOn()).toBe(false);
    expect(getQueuedPressDirections()).toEqual([]);
  });
});
