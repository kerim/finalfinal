// @vitest-environment jsdom
//
// t-c51215b8 (break-zoom-notes, B1; plan-v2-addendum-FB, judge rulings M1 to M3): what a Notes/Bibliography rebuild push
// (`setContentWithBlockIds` with `preserveUserBlocks`) does with a block the page holds under a REAL id that the push does not name.
//
// Before B1 every such block counted as "deleted by the rebuild" and was dropped from the page. That lost a new paragraph whose row
// had been saved empty (Swift's assembly leaves an empty row out of the push) while the typing in it was still on its way: the
// lost-paragraph bug. Now the page drops an unnamed real id only when it positively knows the block belonged to Notes or
// Bibliography, by one of three checks (`isOldManaged` in api-content.ts and `unnamedIdsKnownManaged`):
//   (i)   the id is in the current managed set (`getManagedBlockIds`),
//   (ii)  the block is a footnote definition paragraph (`[^n]: …`),
//   (iii) the block sits inside a Notes/Bibliography run (known-managed entries directly before and after its run).
// Each check has one test below that fails when that check alone is removed (judge M3). The cases from the addendum are here too:
// (1) a Notes renumber that leaves out a definition, (2) a real-id paragraph inside the Notes run (= the (iii) test), M2's
// paragraph after the last Bibliography entry, and M1's duplicate lock.
//
// Harness: a real Milkdown editor with the plugins main.ts loads for these node types (section breaks, the bibliography and its end
// marker, footnotes), real ids seeded as a load leaves them, and the real push.

import { defaultValueCtx, Editor, editorViewCtx, rootCtx } from '@milkdown/kit/core';
import { history } from '@milkdown/kit/plugin/history';
import { commonmark } from '@milkdown/kit/preset/commonmark';
import { gfm } from '@milkdown/kit/preset/gfm';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it } from 'vitest';
import { setContentWithBlockIds, syncBlockIds } from '../api-content';
import { bibliographyEndMarkerPlugin } from '../bibliography-end-marker-plugin';
import { bibliographyPlugin } from '../bibliography-plugin';
import {
  blockIdPlugin,
  getAllBlockIds,
  resetBlockIdState,
  setBlockIdsForTopLevel,
  setBlockIdZoomMode,
  setManagedBlockIds,
} from '../block-id-plugin';
import { blockSyncPlugin, resetAndSnapshot, resetBlockSyncState } from '../block-sync-plugin';
import { setContentHasBeenSet, setEditorInstance } from '../editor-state';
import { footnotePlugin } from '../footnote-plugin';
import { highlightPlugin } from '../highlight-plugin';
import { sectionBreakPlugin } from '../section-break-plugin';

const END = '<!-- ::auto-bibliography-end:: -->';

let editor: Editor | null = null;

async function makeEditor(markdown: string): Promise<EditorView> {
  const div = document.createElement('div');
  document.body.appendChild(div);
  editor = await Editor.make()
    .config((ctx) => {
      ctx.set(rootCtx, div);
      ctx.set(defaultValueCtx, markdown);
    })
    // main.ts's order for the plugins this test needs.
    .use(blockIdPlugin)
    .use(blockSyncPlugin)
    .use(sectionBreakPlugin)
    .use(bibliographyPlugin)
    .use(bibliographyEndMarkerPlugin)
    .use(footnotePlugin)
    .use(commonmark)
    .use(gfm)
    .use(highlightPlugin)
    .use(history)
    .create();
  setEditorInstance(editor);
  setContentHasBeenSet(true);
  return editor.ctx.get(editorViewCtx);
}

/** The state a load leaves behind: one id per top-level block, the managed set, a block-sync baseline. */
function seed(view: EditorView, ids: string[], managedIds: string[]): void {
  setBlockIdsForTopLevel(ids, view.state.doc);
  setManagedBlockIds(managedIds);
  resetAndSnapshot(view.state.doc);
}

/** The Notes/Bibliography push, as ContentView+FootnoteHandlers.swift sends it. */
function push(markdown: string, ids: string[], managedIds: string[]): string {
  const merged = setContentWithBlockIds(markdown, ids, { managedBlockIds: managedIds, preserveUserBlocks: true });
  expect(typeof merged, 'the merge fell back or the push failed').toBe('string');
  return merged as string;
}

function pageIds(): string[] {
  return Array.from(getAllBlockIds().entries())
    .sort(([a], [b]) => a - b)
    .map(([, id]) => id);
}

describe('B1: a Notes/Bibliography push keeps a user block it does not name (t-c51215b8)', () => {
  afterEach(() => {
    editor?.destroy();
    editor = null;
    setEditorInstance(null);
    resetBlockSyncState();
    resetBlockIdState();
    setBlockIdZoomMode(false);
  });

  it('case (1): a Notes renumber that leaves out a definition removes it from the page', async () => {
    const view = await makeEditor(
      '# Chapter\n\nOne[^1] and two[^2].\n\n# Notes\n\n[^1]: The first note.\n\n[^2]: The second note.'
    );
    seed(view, ['id-h', 'id-p', 'id-notes', 'id-d1', 'id-d2'], ['id-notes', 'id-d1', 'id-d2']);

    const merged = push(
      '# Chapter\n\nOne[^1] and two.\n\n# Notes\n\n[^1]: The first note.',
      ['id-h', 'id-p', 'id-notes', 'id-d1'],
      ['id-notes', 'id-d1']
    );

    expect(merged).toContain('[^1]: The first note.');
    expect(merged, 'expected page not to contain "[^2]:"').not.toContain('[^2]:');
    expect(merged).not.toContain('The second note.');
    expect(pageIds()).not.toContain('id-d2');
  });

  it('(i) an unnamed id in the current managed set is dropped (a Notes paragraph that is not a definition, Notes removed)', async () => {
    // id-n1 is guarded by check (i) alone: not a definition, its run ends the document (no known-managed block after it), and the
    // structural Notes span stops at a real id.
    const view = await makeEditor('# Chapter\n\nBody text.\n\n# Notes\n\nA paragraph the Notes section held.');
    seed(view, ['id-h', 'id-p', 'id-notes', 'id-n1'], ['id-notes', 'id-n1']);

    const merged = push('# Chapter\n\nBody text.', ['id-h', 'id-p'], []);

    expect(merged).toContain('Body text.');
    expect(merged, 'check (i): a managed-set id the push left out is still on the page').not.toContain(
      'A paragraph the Notes section held.'
    );
    expect(pageIds()).not.toContain('id-n1');
  });

  it('(ii) an unnamed footnote definition paragraph is dropped even outside the managed set and between user blocks', async () => {
    const view = await makeEditor(
      '# Chapter\n\nFirst[^9] paragraph.\n\n[^9]: A stray definition.\n\nSecond paragraph.'
    );
    seed(view, ['id-h', 'id-p1', 'id-d9', 'id-p2'], []);

    const merged = push('# Chapter\n\nFirst paragraph.\n\nSecond paragraph.', ['id-h', 'id-p1', 'id-p2'], []);

    expect(merged).toContain('Second paragraph.');
    expect(merged, 'check (ii): the unnamed definition is still on the page').not.toContain('A stray definition.');
    expect(pageIds()).not.toContain('id-d9');
  });

  it('(iii) = case (2): a real-id paragraph inside the Notes run that the push leaves out is dropped', async () => {
    const view = await makeEditor(
      '# Chapter\n\nOne[^1] and two[^2].\n\n# Notes\n\n[^1]: The first note.\n\nStray prose in the Notes.\n\n[^2]: The second note.'
    );
    // id-x is not in the managed set (so check (i) does not see it) and is not a definition (check (ii)).
    seed(view, ['id-h', 'id-p', 'id-notes', 'id-d1', 'id-x', 'id-d2'], ['id-notes', 'id-d1', 'id-d2']);

    const merged = push(
      '# Chapter\n\nOne[^1] and two[^2].\n\n# Notes\n\n[^1]: The first note.\n\n[^2]: The second note.',
      ['id-h', 'id-p', 'id-notes', 'id-d1', 'id-d2'],
      ['id-notes', 'id-d1', 'id-d2']
    );

    expect(merged).toContain('[^2]: The second note.');
    expect(merged, 'check (iii): the paragraph inside the Notes run is still on the page').not.toContain(
      'Stray prose in the Notes.'
    );
    expect(pageIds()).not.toContain('id-x');
  });

  it('M2: a real-id paragraph after the last Bibliography entry, not named by the push, stays on the page', async () => {
    const view = await makeEditor(
      `# Chapter\n\nBody text.\n\n# Bibliography\n\nAuthor, A. An entry.\n\n${END}\n\nA paragraph typed after the bibliography.`
    );
    seed(view, ['id-h', 'id-p', 'id-bib', 'id-e1', 'id-after'], ['id-bib', 'id-e1']);

    const merged = push(
      `# Chapter\n\nBody text.\n\n# Bibliography\n\nAuthor, A. An entry.\n\n${END}`,
      ['id-h', 'id-p', 'id-bib', 'id-e1'],
      ['id-bib', 'id-e1']
    );

    expect(merged).toContain('Author, A. An entry.');
    expect(merged).toContain('A paragraph typed after the bibliography.');
    expect(pageIds()).toContain('id-after');
  });

  it('a new paragraph between two body paragraphs, not named by the push (its row was saved empty), stays with its text', async () => {
    const view = await makeEditor(
      '# Chapter\n\nP3 follows the break.\n\nTyped into the new paragraph.\n\nP4 is next.\n\n# Notes\n\n[^1]: The first note.'
    );
    seed(view, ['id-h', 'id-p3', 'id-new', 'id-p4', 'id-notes', 'id-d1'], ['id-notes', 'id-d1']);

    const merged = push(
      '# Chapter\n\nP3 follows the break.\n\nP4 is next.\n\n# Notes\n\n[^1]: The first note.',
      ['id-h', 'id-p3', 'id-p4', 'id-notes', 'id-d1'],
      ['id-notes', 'id-d1']
    );

    expect(merged).toContain('Typed into the new paragraph.');
    expect(pageIds()).toEqual(['id-h', 'id-p3', 'id-new', 'id-p4', 'id-notes', 'id-d1']);
  });

  it('#28: with no end marker and a stale managed set, a deleted last Bibliography entry is not kept as user text', async () => {
    const view = await makeEditor('# Chapter\n\nBody text.\n\n# Bibliography\n\nEntry A.\n\nEntry B.');
    seed(view, ['id-h', 'id-p', 'id-bib', 'id-a', 'id-b'], []); // the managed set was cleared (a plain setContent)

    const merged = push(
      '# Chapter\n\nBody text.\n\n# Bibliography\n\nEntry A changed.',
      ['id-h', 'id-p', 'id-bib', 'id-a2'],
      ['id-bib', 'id-a2']
    );

    expect(merged).toContain('Entry A changed.');
    expect(merged, 'the deleted last Bibliography entry was kept as user text').not.toContain('Entry B.');
    expect(merged).toContain('Body text.');
  });

  // Final acceptance, item 1: the #28 rule (a run that ends the document after a known-managed block is dropped) covers the
  // Bibliography only. A book that ends with Notes, no Bibliography: the user pressed Return at the end of the last footnote and typed;
  // that paragraph has a real id the push does not name. It is the user's and stays (judge M2).
  it('item 1: Notes last, no Bibliography, a real-id paragraph typed after the last footnote stays after a Notes push', async () => {
    const view = await makeEditor(
      '# Chapter\n\nOne[^1].\n\n# Notes\n\n[^1]: The note.\n\nMy own paragraph after the notes.'
    );
    seed(view, ['id-h', 'id-p', 'id-notes', 'id-d1', 'id-mine'], ['id-notes', 'id-d1']);

    const merged = push(
      '# Chapter\n\nOne[^1].\n\n# Notes\n\n[^1]: The note.',
      ['id-h', 'id-p', 'id-notes2', 'id-d12'],
      ['id-notes2', 'id-d12']
    );

    expect(merged, 'the paragraph typed after the last footnote was dropped').toContain(
      'My own paragraph after the notes.'
    );
    expect(merged.split('My own paragraph after the notes.').length - 1).toBe(1);
    expect(merged.split('The note.').length - 1, 'the old definition was kept as well').toBe(1);
    expect(pageIds()).toContain('id-mine');
  });

  it('#6: a footnote continuation paragraph at the end of the book is not shown twice after a whole-document write and a new footnote', async () => {
    const view = await makeEditor(
      '# Chapter\n\nOne[^1].\n\n# Notes\n\n[^1]: First part of the note.\n\nSecond paragraph of the note.'
    );
    seed(view, ['id-h', 'id-p', 'old-nh', 'old-d1', 'old-cont'], ['old-nh', 'old-d1', 'old-cont']);
    // The whole-document write gave the Notes rows new ids; its id push carries them as the managed set.
    syncBlockIds(['id-h', 'id-p', 'nh', 'd1', 'cont'], false, undefined, { managedBlockIds: ['nh', 'd1', 'cont'] });

    const merged = push(
      '# Chapter\n\nOne[^1] two[^2].\n\n# Notes\n\n[^1]: First part of the note.\n\nSecond paragraph of the note.\n\n[^2]: New.',
      ['id-h', 'id-p', 'nh2', 'd12', 'cont2', 'd22'],
      ['nh2', 'd12', 'cont2', 'd22']
    );

    expect(merged.split('Second paragraph of the note.').length - 1, 'the continuation paragraph shows twice').toBe(1);
    expect(merged.split('# Notes').length - 1, 'the Notes heading shows twice').toBe(1);
  });

  it('M1 lock: a kept block X and the push naming the same text under a new id Y (not Notes/Bibliography) shows the text once, as X', async () => {
    const view = await makeEditor(
      '# Chapter\n\nFirst paragraph.\n\nThe same text.\n\n# Notes\n\n[^1]: The first note.'
    );
    seed(view, ['id-h', 'id-p', 'id-x', 'id-notes', 'id-d1'], ['id-notes', 'id-d1']);

    const merged = push(
      '# Chapter\n\nFirst paragraph.\n\nThe same text.\n\n# Notes\n\n[^1]: The first note.',
      ['id-h', 'id-p', 'id-y', 'id-notes', 'id-d1'],
      ['id-notes', 'id-d1']
    );

    expect(merged.split('The same text.').length - 1, 'the paragraph shows twice').toBe(1);
    expect(pageIds()).toContain('id-x');
    expect(pageIds(), 'the push copy Y was inserted').not.toContain('id-y');
  });
});
