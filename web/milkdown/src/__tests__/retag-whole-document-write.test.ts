// @vitest-environment jsdom
//
// t-c51215b8 (break-zoom-notes, R1/R2; m1-verdict.md): the page's re-tag after a whole-document write (Swift's `pushBlockIds` with no
// zoom range, which lands in `syncBlockIds(ids, false, expected)`). The idle backup, Save Version and export rewrite every row; the
// non-heading rows come back under fresh ids. A slot the alignment withholds (a type or blank mismatch) used to KEEP its old id,
// which no row has any more: typing in it was refused by Swift and a later Notes push dropped it. Now the slot takes a temp id and
// goes out as an insert with the page's text, and the pushed id no slot took goes out as a delete, in the same report.

import { defaultValueCtx, Editor, editorViewCtx, rootCtx } from '@milkdown/kit/core';
import { commonmark } from '@milkdown/kit/preset/commonmark';
import { gfm } from '@milkdown/kit/preset/gfm';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { getContentForWholeWrite, syncBlockIds } from '../api-content';
import {
  blockIdPlugin,
  getAllBlockIds,
  resetBlockIdState,
  setBlockIdsForTopLevel,
  setBlockIdZoomMode,
  setManagedBlockIds,
} from '../block-id-plugin';
import { blockSyncPlugin, resetAndSnapshot, resetBlockSyncState } from '../block-sync-plugin';
import { setEditorInstance } from '../editor-state';
import { footnotePlugin } from '../footnote-plugin';
import { highlightPlugin } from '../highlight-plugin';
import type { ExpectedBlockMeta } from '../types';
import { takePendingAsReport } from './pending-for-test';

let editor: Editor | null = null;

async function makeEditor(markdown: string): Promise<EditorView> {
  const div = document.createElement('div');
  document.body.appendChild(div);
  editor = await Editor.make()
    .config((ctx) => {
      ctx.set(rootCtx, div);
      ctx.set(defaultValueCtx, markdown);
    })
    .use(commonmark)
    .use(gfm)
    .use(highlightPlugin)
    .use(blockIdPlugin)
    .use(blockSyncPlugin)
    .create();
  setEditorInstance(editor);
  return editor.ctx.get(editorViewCtx);
}

/** The page as main.ts builds it for the plugins this input needs (footnote definitions as paragraphs with a `footnote_def` atom). */
async function makeFootnoteEditor(markdown: string): Promise<EditorView> {
  const div = document.createElement('div');
  document.body.appendChild(div);
  editor = await Editor.make()
    .config((ctx) => {
      ctx.set(rootCtx, div);
      ctx.set(defaultValueCtx, markdown);
    })
    .use(blockIdPlugin)
    .use(blockSyncPlugin)
    .use(footnotePlugin)
    .use(commonmark)
    .use(gfm)
    .use(highlightPlugin)
    .create();
  setEditorInstance(editor);
  return editor.ctx.get(editorViewCtx);
}

function pageIds(): string[] {
  return Array.from(getAllBlockIds().entries())
    .sort(([a], [b]) => a - b)
    .map(([, id]) => id);
}

const heading: ExpectedBlockMeta = { blockType: 'heading', nonEmpty: true };
const paragraph: ExpectedBlockMeta = { blockType: 'paragraph', nonEmpty: true };

/** Swift's whole-document write, page side: the read it makes (with the token the page keeps). */
function readForWholeWrite(): number {
  const { token } = getContentForWholeWrite();
  expect(token, 'premise: the page recorded the read').toBeGreaterThan(0);
  return token;
}

/** Return at the end of top-level block `index` (a new, empty paragraph with a temp id after it). */
function returnAfter(view: EditorView, index: number): void {
  let end = -1;
  view.state.doc.forEach((node, offset, i) => {
    if (i === index) end = offset + node.nodeSize - 1;
  });
  view.dispatch(view.state.tr.split(end));
}

/** The text of top-level block `index` deleted (the block stays, blank). */
function blank(view: EditorView, index: number): void {
  let range: { from: number; to: number } | null = null;
  view.state.doc.forEach((node, offset, i) => {
    if (i === index) range = { from: offset + 1, to: offset + node.nodeSize - 1 };
  });
  const r = range as unknown as { from: number; to: number };
  view.dispatch(view.state.tr.delete(r.from, r.to));
}

/** Top-level block `index` removed. */
function removeBlockAt(view: EditorView, index: number): void {
  let range: { from: number; to: number } | null = null;
  view.state.doc.forEach((node, offset, i) => {
    if (i === index) range = { from: offset, to: offset + node.nodeSize };
  });
  const r = range as unknown as { from: number; to: number };
  view.dispatch(view.state.tr.delete(r.from, r.to));
}

function seed(view: EditorView, ids: string[]): void {
  setBlockIdsForTopLevel(ids, view.state.doc);
  setManagedBlockIds([]);
  resetAndSnapshot(view.state.doc);
}

describe('R1 and review fixes 1-2: the re-tag after a whole-document write (t-c51215b8)', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    editor?.destroy();
    editor = null;
    setEditorInstance(null);
    resetBlockSyncState();
    resetBlockIdState();
    setBlockIdZoomMode(false);
  });

  it('review fix 2 (the probe): a block added after the read keeps its temp id and goes out once; no row of the page is deleted', async () => {
    const view = await makeEditor('# H1\n\nP1.\n\nP2.\n\n# H2\n\nP3.');
    seed(view, ['old-h1', 'old-p1', 'old-p2', 'old-h2', 'old-p3']);
    const token = readForWholeWrite();
    returnAfter(view, 1); // NEW, blank, after P1: the page is one block ahead of the rows the write is writing
    const newId = pageIds()[2];
    expect(newId.startsWith('temp-'), `premise: the new paragraph has a temp id, got ${newId}`).toBe(true);

    syncBlockIds(['h1', 'p1', 'p2', 'h2', 'p3'], false, [heading, paragraph, paragraph, heading, paragraph], {
      wholeDocumentWrite: true,
      readToken: token,
    });

    expect(pageIds()).toEqual(['h1', 'p1', newId, 'p2', 'h2', 'p3']);
    const report = takePendingAsReport();
    expect(report.deletes, 'a row the page still shows was deleted').toEqual([]);
    expect(
      report.inserts.map((i) => i.tempId),
      'the new paragraph must go out exactly once'
    ).toEqual([newId]);
    expect(report.inserts[0].afterBlockId).toBe('p1');
    expect(report.inserts[0].beforeBlockId).toBe('p2');
    expect(report.updates).toEqual([]);
  });

  it('review fix 2 (guards c, d): a push with more ids than the read sends no deletes and logs PARITY MISMATCH', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    const view = await makeEditor('# Heading\n\nPara one.\n\nPara two.');
    seed(view, ['old-h', 'old-p1', 'old-p2']);
    const token = readForWholeWrite();

    syncBlockIds(
      ['h', 'p1', 'p2', 'extra-1', 'extra-2'],
      false,
      [heading, paragraph, paragraph, paragraph, paragraph],
      {
        wholeDocumentWrite: true,
        readToken: token,
      }
    );

    expect(takePendingAsReport().deletes, 'a parity mismatch must send no deletes').toEqual([]);
    expect(warn.mock.calls.some((call) => String(call[0]).includes('PARITY MISMATCH'))).toBe(true);
  });

  it('review fix 2: a block blanked after the read takes its new id and its blank text goes out as an update (the stale-id repro)', async () => {
    const view = await makeEditor('# Heading\n\nPara one.\n\nPara two.');
    seed(view, ['old-h', 'old-p1', 'old-p2']);
    const token = readForWholeWrite();
    blank(view, 2);

    syncBlockIds(['new-h', 'new-p1', 'new-p2'], false, [heading, paragraph, paragraph], {
      wholeDocumentWrite: true,
      readToken: token,
    });

    expect(pageIds(), 'the blanked block must not keep an id no row has').toEqual(['new-h', 'new-p1', 'new-p2']);
    const report = takePendingAsReport();
    expect(report.deletes).toEqual([]);
    expect(report.inserts).toEqual([]);
    expect(report.updates.map((u) => [u.id, u.textContent])).toEqual([['new-p2', '']]);
  });

  it('review fix 1: an id push that is not a whole-document write keeps the ids and sends nothing, even after a recorded read', async () => {
    const view = await makeEditor('# Heading\n\nPara one.\n\nPara two.');
    seed(view, ['old-h', 'old-p1', 'old-p2']);
    const token = readForWholeWrite();
    removeBlockAt(view, 2);

    syncBlockIds(['new-h', 'new-p1', 'new-p2'], false, [heading, paragraph, paragraph], {
      wholeDocumentWrite: false,
      readToken: token,
    });

    expect(pageIds()).toEqual(['new-h', 'new-p1']);
    expect(takePendingAsReport().deletes, 'a push that is not a whole-document write sent deletes').toEqual([]);
  });

  it('review fix 1: the insert and delete a whole-document re-tag queued survive a reset before they are reported', async () => {
    const view = await makeEditor('# Heading\n\nPara one.\n\nPara two.');
    seed(view, ['old-h', 'old-p1', 'old-p2']);
    const token = readForWholeWrite();
    removeBlockAt(view, 2);
    returnAfter(view, 1);
    const newId = pageIds()[2];

    syncBlockIds(['new-h', 'new-p1', 'new-p2'], false, [heading, paragraph, paragraph], {
      wholeDocumentWrite: true,
      readToken: token,
    });
    // A settle resets the maps before the outbox could post them (sync paused, a press latched).
    resetAndSnapshot(view.state.doc);

    const report = takePendingAsReport();
    expect(report.deletes, 'the delete was lost in the reset').toEqual(['new-p2']);
    expect(
      report.inserts.map((i) => i.tempId),
      'the insert was lost in the reset'
    ).toEqual([newId]);
  });

  it('control: with nothing changed since the read the re-tag sends nothing', async () => {
    const view = await makeEditor('# Heading\n\nPara one.\n\nPara two.');
    seed(view, ['old-h', 'old-p1', 'old-p2']);
    const token = readForWholeWrite();

    syncBlockIds(['new-h', 'new-p1', 'new-p2'], false, [heading, paragraph, paragraph], {
      wholeDocumentWrite: true,
      readToken: token,
    });

    expect(pageIds()).toEqual(['new-h', 'new-p1', 'new-p2']);
    expect(takePendingAsReport()).toEqual({ updates: [], inserts: [], deletes: [] });
  });

  it('the zoomed re-tag is unchanged: a withheld slot keeps the id it had and nothing is sent', async () => {
    const view = await makeEditor('# Heading\n\nPara one.\n\nPara two.');
    seed(view, ['old-h', 'old-p1', 'old-p2']);

    syncBlockIds(['new-h', 'new-p1', 'new-y'], true, [heading, paragraph, heading]);

    expect(pageIds()).toEqual(['new-h', 'new-p1', 'old-p2']);
    expect(takePendingAsReport()).toEqual({ updates: [], inserts: [], deletes: [] });
  });

  // The live test's input (BlockIdAlignmentHardeningLiveTests): a footnote definition blanked after the write read it.
  it("the live test's input after a whole-document read: the blanked footnote definition takes its new id, blanked", async () => {
    const view = await makeFootnoteEditor('# Heading\n\n[^1]: Some real footnote text.');
    seed(view, ['real-h', 'real-p']);
    expect(view.state.doc.child(1).firstChild?.type.name, 'premise: a footnote definition').toBe('footnote_def');
    const token = readForWholeWrite();
    blank(view, 1);

    syncBlockIds(['new-h', 'new-p'], false, [heading, paragraph], { wholeDocumentWrite: true, readToken: token });

    expect(pageIds()).toEqual(['new-h', 'new-p']);
    const report = takePendingAsReport();
    expect(report.deletes).toEqual([]);
    expect(report.updates.map((u) => u.id)).toEqual(['new-p']);
  });
});
