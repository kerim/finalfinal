// @vitest-environment jsdom
//
// t-79d7c9ea: after the OLD slow undo -- `performStructuralSwap`, then Swift's id push (`syncBlockIds`), then
// `finishStructuralSwapSettle` -- the blocks must be PAINTED with the ids the editor's id map holds, so a Cmd-click on a heading
// (heading-zoom-click-handler.ts reads `data-block-id` off the DOM) zooms into a section that exists.
//
// The bug: the swap puts the saved EditorState back (`view.updateState`), and `data-block-id` is painted from THAT state's block-id
// plugin state, which still names the ids map the state had when it was saved (the pre-operation ids). `syncBlockIds` only fills the
// live map and repaints with a step-less dispatch, which does not touch the plugin state -- so the blocks kept showing the old ids
// until the next typed character, while the map (and the database) held the new ones.
//
// Every id test before this one asserts on the id MAP, which was always right. These assert on the rendered attribute and on what a
// real Cmd-click sends, which is what the user's gesture reads. The harness (editor-first-harness.ts) is the real thing: a real
// Milkdown editor with the block-id, block-sync and history plugins; Swift's side of the conversation is played by the test.

import type { EditorView } from '@milkdown/kit/prose/view';
import { describe, expect, it, vi } from 'vitest';
import { syncBlockIds } from '../api-content';
import { deleteSectionEditorFirst } from '../api-section-delete';
// Imported for its side effect: installs the capture-phase mousedown/click listeners on `document` (the Cmd-click gesture).
import '../heading-zoom-click-handler';
import {
  finishStructuralSwapSettle,
  performStructuralSwap,
  receiveUndoOutcome,
  setUndoDescriptor,
} from '../undo-coordinator';
import {
  heading,
  idsInOrder,
  load,
  makeEditor,
  para,
  pressRedo,
  pressUndo,
  type Spec,
  swiftFinishesRedo,
} from './editor-first-harness';

const OP = 'eeeeeeee-1111-2222-3333-444444444444';

// The document, and what deleting Section A leaves of it. The ids the editor holds before the delete are the spec names.
const DOC = [
  heading('h1', 1, 'Chapter'),
  para('p1', 'Chapter body.'),
  heading('a', 2, 'Section A'),
  para('pa', 'A body.'),
  heading('b', 2, 'Section B'),
  para('pb', 'B body.'),
];
const POST_OP = DOC.filter((s) => !['a', 'pa'].includes(s.name));

// The ids Swift's database job writes for the blocks the swap brings in: fresh for every block (the worst case, as for a whole
// restore), so they can never be mistaken for the ids the blocks had before.
const PRE_IDS = DOC.map((s) => `n-${s.name}`); // pushed after the undo
const POST_IDS = POST_OP.map((s) => `m-${s.name}`); // pushed after the redo
const HEADING_IDS_AFTER_UNDO = ['n-h1', 'n-a', 'n-b'];

/** What Swift's `editorPayload` gives for these blocks (the part `syncBlockIds` reads). */
function expectedBlocks(specs: Spec[]) {
  return specs.map((s) => ({ blockType: s.md.startsWith('#') ? 'heading' : 'paragraph', nonEmpty: true }));
}

/** The legacy sequence Swift runs today around the swap: the swap, the id push from the database (`syncBlockIds`), the settle. */
function legacySwap(direction: 'undo' | 'redo', ids: string[], specs: Spec[]): void {
  expect(performStructuralSwap(OP, direction), `${direction}: the swap`).toBe(true);
  syncBlockIds(ids, false, expectedBlocks(specs));
  expect(finishStructuralSwapSettle(), `${direction}: the settle`).toBe(true);
}

/** The `data-block-id` attribute of every block the editor paints, in document order. */
function paintedIds(view: EditorView): (string | null)[] {
  return Array.from(view.dom.querySelectorAll('[data-block-id]')).map((el) => el.getAttribute('data-block-id'));
}

/** Delete Section A (editor-first), press Cmd-Z so it routes to the delete, and run the OLD slow undo with `PRE_IDS`. */
async function slowUndoOfSectionDelete() {
  const made = await makeEditor();
  await load(DOC);
  const r = deleteSectionEditorFirst(OP, 'a', []);
  expect(r.ok, `the delete: ${r.reason}`).toBe(true);
  expect(pressUndo(made.view, OP), 'Cmd-Z routes to the delete').toBe(true);
  legacySwap('undo', PRE_IDS, DOC);
  setUndoDescriptor({ redoTopOpId: OP });
  receiveUndoOutcome(OP, 'performed');
  return made;
}

describe('data-block-id after the old slow undo', () => {
  it('paints the ids the swap pushed, not the ids the blocks had before the operation', async () => {
    const { view } = await slowUndoOfSectionDelete();

    expect(idsInOrder(), 'the id map holds the pushed ids (it always did)').toEqual(PRE_IDS);
    expect(paintedIds(view), 'the DOM paints the same ids as the map').toEqual(PRE_IDS);
  });

  it('a Cmd-click on each heading after the slow undo zooms into an id that exists', async () => {
    const { view } = await slowUndoOfSectionDelete();
    const zoomHeadingClicked = { postMessage: vi.fn() };
    (window as any).webkit.messageHandlers.zoomHeadingClicked = zoomHeadingClicked;

    const headings = Array.from(view.dom.querySelectorAll<HTMLElement>('h1, h2, h3, h4, h5, h6'));
    expect(
      headings.map((h) => h.textContent),
      'premise: the restored document is on screen'
    ).toEqual(['Chapter', 'Section A', 'Section B']);
    for (const h of headings)
      h.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, metaKey: true }));

    const sent = zoomHeadingClicked.postMessage.mock.calls.map((call) => (call[0] as { blockId: string }).blockId);
    expect(sent, 'each Cmd-click zooms into the heading its click landed on, by the id the map holds').toEqual(
      HEADING_IDS_AFTER_UNDO
    );
    for (const id of sent) expect(idsInOrder(), `the id ${id} exists`).toContain(id);
  });

  it('after the redo that follows, the DOM paints the redo ids', async () => {
    const { view } = await slowUndoOfSectionDelete();

    expect(pressRedo(view, OP), 'Cmd-Shift-Z routes to the undone delete').toBe(true);
    legacySwap('redo', POST_IDS, POST_OP);
    swiftFinishesRedo(OP, { undoTopOpId: OP });

    expect(idsInOrder(), 'the id map holds the redo ids').toEqual(POST_IDS);
    expect(paintedIds(view), 'the DOM paints the same ids as the map').toEqual(POST_IDS);
  });
});
