// @vitest-environment jsdom
//
// coder-cedar (break-zoom-notes; VM run-1795754140-81046, V1 "Cedar paragraph typed after that one." in 0 rows): a paragraph typed
// while a Notes rebuild push is on its way was saved and then deleted again, while the page still showed it.
//
// What happened, step by step (the app log of that run):
//   1. The Notes push (`setContentWithBlockIds` with `preserveUserBlocks`) first flushes the typing still in the debounce: Cedar's
//      insert goes out at once as a numbered report, under its temp id.
//   2. The merge keeps Cedar's block under that temp id, and the push takes the baseline its frame-later detection will diff against
//      (`deferredSnapshotAndUnpause`): it names the temp id.
//   3. Swift applies the report and acknowledges it with the new row's id. That acknowledgement reached the page BEFORE the frame:
//      the block took the row's id, and the plugin's own snapshot was re-keyed (`updateSnapshotIds`), but the push's baseline was not.
//   4. The frame's detection found the temp id gone from the page, reported it deleted (a real id that is new to a baseline is never
//      an insert), and Swift, resolving the temp id to the new row, deleted Cedar's row.
// The fix: a baseline held across that frame is re-keyed by every acknowledgement that lands in it (`holdBaselineForConfirmations`,
// block-sync-plugin.ts). The heading-level fix (`updateHeadingLevels`) holds a baseline across a frame the same way and is covered too.
//
// Harness: a real Milkdown editor with main.ts's plugins for these blocks, the REAL outbox (`__resetReportOutboxForTest` with a poster
// that plays Swift: each report is applied to the test's rows at once, an insert minting `row-<report>-<k>`), and Swift's
// acknowledgement through the real page API (`ackReportsApi`), sent either inside the push's frame or after it.
//
// Break patch rv-confirm-race (in api-content.ts `deferredSnapshotAndUnpause`, the baseline is not held:
// `if (baseline) holdBaselineForConfirmations(baseline);` removed). Predicted failure: the two "inside the frame" tests, with
// `the rows lost "Cedar paragraph typed after that one."`.

import { defaultValueCtx, Editor, editorViewCtx, rootCtx } from '@milkdown/kit/core';
import { history } from '@milkdown/kit/plugin/history';
import { commonmark } from '@milkdown/kit/preset/commonmark';
import { gfm } from '@milkdown/kit/preset/gfm';
import { TextSelection } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it } from 'vitest';
import { ackReportsApi, setContentWithBlockIds, updateHeadingLevels } from '../api-content';
import { bibliographyEndMarkerPlugin } from '../bibliography-end-marker-plugin';
import { bibliographyPlugin } from '../bibliography-plugin';
import { blockIdPlugin, getAllBlockIds, resetBlockIdState, setBlockIdZoomMode } from '../block-id-plugin';
import {
  type BlockChanges,
  blockSyncPlugin,
  flushPendingBlockChanges,
  isSyncPaused,
  resetBlockSyncState,
} from '../block-sync-plugin';
import { setContentHasBeenSet, setEditorInstance } from '../editor-state';
import { footnotePlugin } from '../footnote-plugin';
import { highlightPlugin } from '../highlight-plugin';
import { __resetReportOutboxForTest, flushReportsNow, reportSession, setReportHoldProbe } from '../report-outbox';
import { sectionBreakPlugin } from '../section-break-plugin';
import { isTypingPushHeld } from '../undo-coordinator';

const CEDAR = 'Cedar paragraph typed after that one.';

let editor: Editor | null = null;

/** Swift's rows: id → text. Each report is applied the moment it is posted, as Swift takes it in. */
const rows = new Map<string, string>();
/** temp id → the row id Swift minted for it (Swift's temp-id map). */
const tempMap = new Map<string, string>();
/** Reports applied and not yet acknowledged: es → the ids minted for its inserts. */
const unacked = new Map<number, Record<string, string>>();
/** Every report posted, in order. */
let posted: Array<{ es: number; changes: BlockChanges }> = [];

function applyReport(es: number, changes: BlockChanges): void {
  const minted: Record<string, string> = {};
  changes.inserts.forEach((insert, k) => {
    const id = `row-${es}-${k + 1}`;
    minted[insert.tempId] = id;
    tempMap.set(insert.tempId, id);
    rows.set(id, insert.textContent);
  });
  for (const update of changes.updates) {
    const id = tempMap.get(update.id) ?? update.id;
    if (rows.has(id)) rows.set(id, update.textContent);
  }
  for (const deleted of changes.deletes) rows.delete(tempMap.get(deleted) ?? deleted);
  unacked.set(es, minted);
}

function captureReports(): void {
  rows.clear();
  tempMap.clear();
  unacked.clear();
  posted = [];
  __resetReportOutboxForTest({
    enabled: true,
    intervalMs: 0,
    repost: false,
    poster: (body) => {
      if (body.repost === true) return true;
      const es = body.es as number;
      const changes = JSON.parse(body.json as string) as BlockChanges;
      posted.push({ es, changes });
      applyReport(es, changes);
      return true;
    },
  });
  // As main.ts's import of api-content.ts sets it: no report while sync is paused or the typing is held back.
  setReportHoldProbe(() => isSyncPaused() || isTypingPushHeld());
}

/** Swift's acknowledgement of every report posted so far, with the ids it minted. */
function ackAll(): void {
  const idMapping: Record<string, string> = {};
  let through = 0;
  for (const [es, minted] of unacked) {
    Object.assign(idMapping, minted);
    through = Math.max(through, es);
  }
  unacked.clear();
  if (through > 0) ackReportsApi({ session: reportSession(), through, idMapping });
}

function waitForRAF(frames = 3): Promise<void> {
  return new Promise((resolve) => {
    let remaining = frames;
    const step = () => {
      remaining--;
      if (remaining <= 0) resolve();
      else requestAnimationFrame(step);
    };
    requestAnimationFrame(step);
  });
}

/** The debounce and the post, at once. */
function settle(): void {
  flushPendingBlockChanges();
  flushReportsNow();
}

async function makeEditor(): Promise<EditorView> {
  const div = document.createElement('div');
  document.body.appendChild(div);
  editor = await Editor.make()
    .config((ctx) => {
      ctx.set(rootCtx, div);
      ctx.set(defaultValueCtx, '');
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

const BOOK_IDS = ['h1', 'amber', 'h2', 'birch', 'notes', 'd1'];
const BOOK = [
  '# Chapter',
  'Amber paragraph.[^1]',
  '## Section',
  'Birch paragraph.',
  '# Notes',
  '[^1]: The note names its source.',
].join('\n\n');

/** The book loaded the way Swift loads it, with Swift's rows. */
async function load(): Promise<EditorView> {
  const view = await makeEditor();
  captureReports();
  setContentWithBlockIds(BOOK, BOOK_IDS, { managedBlockIds: ['notes', 'd1'] });
  await waitForRAF();
  settle();
  const texts = ['Chapter', 'Amber paragraph.1', 'Section', 'Birch paragraph.', 'Notes', 'The note names its source.'];
  BOOK_IDS.forEach((id, i) => {
    rows.set(id, texts[i]);
  });
  return view;
}

/** Return at the end of Birch and type Cedar, with the debounce still pending (as in the e2e: typed during the rebuild's hold). */
function typeCedarAfterBirch(view: EditorView): void {
  let end = -1;
  view.state.doc.forEach((node, offset) => {
    if (node.textContent === 'Birch paragraph.') end = offset + node.nodeSize - 1;
  });
  expect(end, 'Birch is on the page').toBeGreaterThan(0);
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, end)));
  const event = new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true });
  expect(view.someProp('handleKeyDown', (f) => f(view, event))).toBe(true);
  view.dispatch(view.state.tr.insertText(CEDAR));
}

/** The Notes rebuild's push (ContentView+FootnoteHandlers.swift), built from rows read before Cedar was typed. */
function pushNotes(): void {
  const merged = setContentWithBlockIds(BOOK, ['h1', 'amber', 'h2', 'birch', 'notes-2', 'd1-2'], {
    managedBlockIds: ['notes-2', 'd1-2'],
    preserveUserBlocks: true,
  });
  expect(typeof merged, 'the Notes push fell back to a whole replace').toBe('string');
}

function cedarIdOnPage(view: EditorView): string | undefined {
  const ids = getAllBlockIds();
  let id: string | undefined;
  view.state.doc.forEach((node, offset) => {
    if (node.textContent === CEDAR) id = ids.get(offset);
  });
  return id;
}

function expectCedarSaved(view: EditorView, afterEs: number): void {
  expect([...rows.values()], `the rows lost "${CEDAR}"`).toContain(CEDAR);
  const cedarRow = [...rows.entries()].find(([, text]) => text === CEDAR)?.[0];
  expect(cedarIdOnPage(view), 'the page shows Cedar under its row id').toBe(cedarRow);
  const deletes = posted.filter((p) => p.es > afterEs).flatMap((p) => p.changes.deletes);
  expect(deletes, 'a report after the push deleted a block').toEqual([]);
}

afterEach(async () => {
  if (editor) {
    await editor.destroy();
    editor = null;
  }
  setEditorInstance(null);
  setContentHasBeenSet(false);
  resetBlockIdState();
  resetBlockSyncState();
  setBlockIdZoomMode(false);
  document.body.innerHTML = '';
});

describe('a block typed in a push window keeps its row when Swift acknowledges it inside the push frame (coder-cedar, V1)', () => {
  it('Notes rebuild push: the acknowledgement lands inside the frame', async () => {
    const view = await load();
    const before = posted.length > 0 ? posted[posted.length - 1].es : 0;
    typeCedarAfterBirch(view);
    pushNotes();
    expect(
      posted.some((p) => p.es > before && p.changes.inserts.length === 1),
      "the push's own flush reported the insert"
    ).toBe(true);
    ackAll(); // Swift's acknowledgement, before the push's frame
    await waitForRAF();
    settle();
    expectCedarSaved(view, before);
  });

  it('Notes rebuild push: the acknowledgement lands after the frame (control)', async () => {
    const view = await load();
    const before = posted.length > 0 ? posted[posted.length - 1].es : 0;
    typeCedarAfterBirch(view);
    pushNotes();
    await waitForRAF();
    settle();
    ackAll();
    await waitForRAF();
    settle();
    expectCedarSaved(view, before);
  });

  it('heading-level fix: the acknowledgement lands inside its frame', async () => {
    const view = await load();
    const before = posted.length > 0 ? posted[posted.length - 1].es : 0;
    typeCedarAfterBirch(view);
    updateHeadingLevels([{ blockId: 'h2', newLevel: 2 }]);
    ackAll();
    await waitForRAF();
    settle();
    expectCedarSaved(view, before);
  });
});
