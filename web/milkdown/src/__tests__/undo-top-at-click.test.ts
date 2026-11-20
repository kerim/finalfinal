// @vitest-environment jsdom
//
// Rich Text: a Cmd-Z pressed right after an editor-first click finds that click on top of the undo stack (t-fa730ae3).
//
// Each of the four editor-first clicks -- Delete Section, Duplicate Section, the sidebar drag (reorder) and a Version History restore
// (`replaceRangeEditorFirst`) -- changes the document at once, but Swift records the undo entry and pushes the descriptor
// (`setUndoDescriptor({ undoTopOpId })`) only after the writer's batch and the job's reservation, which on a long book is over a
// second later. A Cmd-Z pressed in that gap saw an empty descriptor, so `decideRouting` answered `fallthrough` and the press went to
// Milkdown's own text undo (it took back earlier typing, or did nothing). Markdown mode had the same gap and closed it by having the
// page set `{ undoTopOpId: opId }` itself when the click succeeds; the four Rich Text entries now do the same.
//
// G1 a Cmd-Z in the gap routes to the click (one `structuralUndoRequested`, the latch held, the typing untouched) -- THE bug test.
// G2 a refused click sets nothing.
// G3 the quick redo, which runs the same inner function as the click, sets nothing (a set there would clear `redoTopOpId` while
//    redo entries remain).
// G4 the slow-undo fallback of a restore calls `replaceRangeEditorFirst` too, under a fresh id Swift never recorded, and puts the
//    whole document back: it is not a click and must leave the descriptor alone (Swift passes the click flag only from the click).
//
// The harness (editor-first-harness.ts) is the real thing: a real Milkdown editor with the block-id, block-sync and history plugins,
// `view.dispatch` wired through the production `runUndoTrackedDispatch`. Swift's side of the conversation is played by the test, and
// G1 presses through `handleUnifiedUndoKeydown` directly: the harness's `pressUndo` would set the descriptor itself.

import { undoDepth } from '@milkdown/kit/prose/history';
import { describe, expect, it } from 'vitest';
import { deleteSectionEditorFirst } from '../api-section-delete';
import { duplicateSectionEditorFirst, redoSectionDuplicateEditorFirst } from '../api-section-duplicate';
import { reorderSectionsEditorFirst } from '../api-section-reorder';
import { redoSectionDeleteEditorFirst, undoSectionDeleteEditorFirst } from '../api-section-undo';
import {
  type ReplaceRangePayload,
  redoReplaceRangeEditorFirst,
  replaceRangeEditorFirst,
} from '../api-structural-replace';
import { getUndoDescriptor, handleUnifiedUndoKeydown, isLatched, setUndoDescriptor } from '../undo-coordinator';
import {
  heading,
  keyZ,
  load,
  makeEditor,
  markdownOf,
  para,
  pressRedo,
  pressUndo,
  type Spec,
  swiftFinishesRedo,
  swiftFinishesUndo,
  typeInto,
} from './editor-first-harness';
import { takePendingAsReport } from './pending-for-test';

// Four chapters, each a heading and one paragraph.
const DOC = [
  heading('c1h', 1, 'Chapter one'),
  para('c1p', 'One body.'),
  heading('c2h', 1, 'Chapter two'),
  para('c2p', 'Two body.'),
  heading('c3h', 1, 'Chapter three'),
  para('c3p', 'Three body.'),
  heading('c4h', 1, 'Chapter four'),
  para('c4p', 'Four body.'),
];

const OP = 'aaaaaaaa-1111-2222-3333-444444444444';
const OTHER_OP = 'bbbbbbbb-1111-2222-3333-444444444444';
const FRESH_OP = 'cccccccc-1111-2222-3333-444444444444';

/** The leaders in the order a reorder plan sends them: `ord('c1h', 'c3h')` is [{id:'c1h'}, {id:'c3h'}]. */
const ord = (...ids: string[]) => ids.map((id) => ({ id }));

/** What Swift's `editorPayload(for:)` gives for these rows: every block here is a heading or a paragraph. */
function payloadOf(
  mode: ReplaceRangePayload['mode'],
  specs: Spec[],
  extra: Partial<ReplaceRangePayload> = {}
): ReplaceRangePayload {
  return {
    mode,
    markdown: markdownOf(specs),
    blockIds: specs.map((s) => s.name),
    expectedBlocks: specs.map((s) => ({ blockType: s.md.startsWith('#') ? 'heading' : 'paragraph', nonEmpty: true })),
    managedIds: [],
    ...extra,
  };
}

/** A Version History "replace this section": chapter two comes back as a restored heading and paragraph. */
const restoreChapterTwo = () =>
  payloadOf('section', [heading('c2h', 1, 'Chapter two restored'), para('c2p-restored', 'Restored body.')], {
    rootBlockId: 'c2h',
  });

/** A whole-document restore: what the slow-undo fallback puts back from the snapshot. */
const wholeDocument = () => payloadOf('whole', DOC, { managedBlockIds: [] });

interface ClickCase {
  name: string;
  /** Runs the click as Swift's click script does (the restore passes the click flag), for a root that exists. */
  click: (opId: string) => { ok: boolean; reason?: string };
  /** The same click aimed at a root id the document does not hold. */
  refusedClick: (opId: string) => { ok: boolean; reason?: string };
}

const CLICKS: ClickCase[] = [
  {
    name: 'Delete Section',
    click: (opId) => deleteSectionEditorFirst(opId, 'c3h', []),
    refusedClick: (opId) => deleteSectionEditorFirst(opId, 'no-such-heading', []),
  },
  {
    name: 'Duplicate Section',
    click: (opId) => duplicateSectionEditorFirst(opId, 'c2h', []),
    refusedClick: (opId) => duplicateSectionEditorFirst(opId, 'no-such-heading', []),
  },
  {
    // Chapter two dragged to after chapter three. (Chapter two after chapter one is where it already is: a no-move plan.)
    name: 'sidebar drag (reorder)',
    click: (opId) => reorderSectionsEditorFirst(opId, 'c2h', [], ord('c1h', 'c3h', 'c2h', 'c4h')),
    refusedClick: (opId) => reorderSectionsEditorFirst(opId, 'no-such-heading', [], ord('c1h', 'c3h', 'c2h', 'c4h')),
  },
  {
    name: 'Version History restore',
    click: (opId) => replaceRangeEditorFirst(opId, restoreChapterTwo(), true),
    refusedClick: (opId) =>
      replaceRangeEditorFirst(
        opId,
        payloadOf('section', [heading('no-such-heading', 1, 'X'), para('xp', 'Y')], { rootBlockId: 'no-such-heading' }),
        true
      ),
  },
];

const requestedOps = (posted: Array<{ handler: string; body: unknown }>, handler: string) =>
  posted.filter((p) => p.handler === handler).map((p) => p.body);

describe('the click sets the undo top itself (t-fa730ae3)', () => {
  it.each(
    CLICKS
  )('G1 ($name): a Cmd-Z pressed before Swift has pushed the descriptor routes to the click, not to a text undo', async ({
    click,
  }) => {
    const { view, posted } = await makeEditor();
    await load(DOC);
    typeInto(view, 'One body', ' typed'); // earlier typing: one text-undo step the press must NOT take back
    expect(undoDepth(view.state)).toBe(1);
    expect(getUndoDescriptor(), 'Swift has pushed nothing yet').toEqual({});

    const result = click(OP);
    expect(result.ok, `the click was refused: ${result.reason}`).toBe(true);
    const docAfterClick = view.state.doc;

    // Swift's push has still not arrived. The press goes straight through the keydown handler, as a real Cmd-Z does.
    const handled = handleUnifiedUndoKeydown(keyZ(false), view, 'undo');

    expect(handled, 'the Cmd-Z in the gap fell through to a text undo').toBe(true);
    expect(requestedOps(posted, 'structuralUndoRequested')).toEqual([{ opId: OP }]);
    expect(isLatched(), 'the press holds the latch until Swift answers').toBe(true);
    expect(view.state.doc.eq(docAfterClick), 'the routing itself changes no document').toBe(true);
    expect(undoDepth(view.state), 'the earlier typing is still a text-undo step').toBe(1);
    expect(getUndoDescriptor(), 'the page itself named the click as the undo top').toEqual({ undoTopOpId: OP });
  });

  it.each(CLICKS)('G2 ($name): a refused click leaves the descriptor exactly as it was', async ({ refusedClick }) => {
    await makeEditor();
    await load(DOC);
    const earlier = { undoTopOpId: OTHER_OP };
    setUndoDescriptor(earlier);

    const result = refusedClick(OP);

    expect(result.ok, 'premise: this click is refused').toBe(false);
    expect(getUndoDescriptor(), 'a refused click set the descriptor').toBe(earlier);
  });

  // The quick redo runs the click's inner function again, under the same id. A set in the inner function would replace the
  // descriptor with `{ undoTopOpId }` and so clear `redoTopOpId`, which `historyEdited` and Cmd-Shift-Z still need.
  describe('G3: the quick redo leaves the descriptor alone', () => {
    it('Delete Section', async () => {
      const { view } = await makeEditor();
      await load(DOC);
      expect(deleteSectionEditorFirst(OP, 'c3h', []).ok).toBe(true);
      expect(pressUndo(view, OP)).toBe(true);
      expect(undoSectionDeleteEditorFirst(OP).ok).toBe(true);
      swiftFinishesUndo(OP, { redoTopOpId: OP });
      takePendingAsReport();
      expect(pressRedo(view, OP)).toBe(true);
      const before = getUndoDescriptor();
      expect(before.redoTopOpId, 'premise: a redo entry exists to be cleared').toBe(OP);

      const redo = redoSectionDeleteEditorFirst(OP, 'c3h', []);

      expect(redo.ok, `reason: ${redo.reason}`).toBe(true);
      expect(getUndoDescriptor(), 'the quick redo changed the descriptor').toEqual(before);
      swiftFinishesRedo(OP, { undoTopOpId: OP });
    });

    it('Duplicate Section', async () => {
      const { view } = await makeEditor();
      await load(DOC);
      const first = duplicateSectionEditorFirst(OP, 'c2h', []);
      expect(first.ok).toBe(true);
      expect(pressUndo(view, OP)).toBe(true);
      expect(undoSectionDeleteEditorFirst(OP).ok).toBe(true);
      swiftFinishesUndo(OP, { redoTopOpId: OP });
      takePendingAsReport();
      expect(pressRedo(view, OP)).toBe(true);
      const before = getUndoDescriptor();
      expect(before.redoTopOpId, 'premise: a redo entry exists to be cleared').toBe(OP);

      const redo = redoSectionDuplicateEditorFirst(OP, 'c2h', [], first.copies);

      expect(redo.ok, `reason: ${redo.reason}`).toBe(true);
      expect(getUndoDescriptor(), 'the quick redo changed the descriptor').toEqual(before);
      swiftFinishesRedo(OP, { undoTopOpId: OP });
    });

    it('Version History restore', async () => {
      const { view } = await makeEditor();
      await load(DOC);
      expect(replaceRangeEditorFirst(OP, restoreChapterTwo(), true).ok).toBe(true);
      expect(pressUndo(view, OP)).toBe(true);
      expect(undoSectionDeleteEditorFirst(OP).ok).toBe(true);
      swiftFinishesUndo(OP, { redoTopOpId: OP });
      takePendingAsReport();
      expect(pressRedo(view, OP)).toBe(true);
      const before = getUndoDescriptor();
      expect(before.redoTopOpId, 'premise: a redo entry exists to be cleared').toBe(OP);

      const redo = redoReplaceRangeEditorFirst(OP, restoreChapterTwo());

      expect(redo.ok, `reason: ${redo.reason}`).toBe(true);
      expect(getUndoDescriptor(), 'the quick redo changed the descriptor').toEqual(before);
      swiftFinishesRedo(OP, { undoTopOpId: OP });
    });
  });

  // Swift's `historyEdited` handler (`handleHistoryEdited`) is not on the structural gate and pushes the stacks as Swift holds them:
  // before the click is recorded, the OLDER top. The page posts `historyEdited` only while its descriptor carries a `redoTopOpId`
  // (`maybeNotifyHistoryEdited`), so a click that leaves the old descriptor in place lets typing in the gap bring that older top back
  // over the click's. The click's own set carries no `redoTopOpId`, which closes that road.
  it.each(
    CLICKS
  )('G5 ($name): typing after the click posts no historyEdited, so Swift cannot push an older undo top over the click', async ({
    click,
  }) => {
    const { view, posted } = await makeEditor();
    await load(DOC);
    // An earlier structural undo left a redo entry: the descriptor Swift pushed names an older undo top and a redo top.
    setUndoDescriptor({ undoTopOpId: OTHER_OP, redoTopOpId: FRESH_OP });
    typeInto(view, 'One body', ' before'); // control: with a redo entry in the descriptor, typing is reported to Swift
    expect(requestedOps(posted, 'historyEdited'), 'premise: the detector is live while a redo entry exists').toEqual([
      {},
    ]);
    setUndoDescriptor({ undoTopOpId: OTHER_OP, redoTopOpId: FRESH_OP }); // Swift has not answered that message yet

    const result = click(OP);
    expect(result.ok, `the click was refused: ${result.reason}`).toBe(true);
    typeInto(view, 'One body', ' after'); // typed in the gap, before Swift records the click

    expect(
      requestedOps(posted, 'historyEdited'),
      'typing after the click was reported to Swift as a history edit'
    ).toEqual([{}]);
    expect(getUndoDescriptor(), 'the click is still the undo top').toEqual({ undoTopOpId: OP });
  });

  // The slow Cmd-Z / Cmd-Shift-Z of a structural operation whose editor has no saved state (`noCheckpoint`) calls
  // `replaceRangeEditorFirst` under a FRESH id (StructuralUndoController+QueuedSnapshotUndo.swift) and puts the whole document back
  // from the snapshot. Swift records nothing under that id, so naming it the undo top would point the next press at an entry that
  // does not exist and, replacing the descriptor, would wipe `redoTopOpId` mid-undo. Only the click passes the click flag.
  it('G4: the slow-undo fallback (replaceRangeEditorFirst without the click flag, fresh id) leaves the descriptor alone', async () => {
    const { view } = await makeEditor();
    await load(DOC);
    typeInto(view, 'One body', ' typed');
    // What Swift has pushed for the entries it recorded, mid-press.
    const pushed = { undoTopOpId: OP, redoTopOpId: OTHER_OP };
    setUndoDescriptor(pushed);

    const result = replaceRangeEditorFirst(FRESH_OP, wholeDocument());

    expect(result.ok, `premise: the whole replace succeeds (reason: ${result.reason})`).toBe(true);
    expect(getUndoDescriptor(), 'the fallback changed the descriptor').toBe(pushed);
  });
});
