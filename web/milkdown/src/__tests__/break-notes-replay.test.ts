// @vitest-environment jsdom
//
// break-zoom-notes, plan v2 P-B1 (bugs t-e983bc1f "§ card after Notes" and t-c51215b8 "lost paragraph after a break"): the page's
// real numbered reports, recorded while a real Milkdown editor is edited the way the bug reports describe, starting from the push a
// Notes rebuild sends (fixtures/break-notes-golden.json, written by Swift: final finalTests/Tier1/BreakNotesGoldenTests.swift).
//
// Each scenario (S1–S11) plays the user's steps with real transactions (real keymaps for Enter and Backspace, the production
// `/break` command, history undo/redo), takes each settled batch as the report the page posts (`flushPendingBlockChanges` then
// `flushReportsNow`, the debounce and the post made at once), and plays Swift's acknowledgement (`ackReportsApi`, minting
// `perm-<report>-<k>` for the k-th insert of a report) when the scenario says so. It records
// {goldenKey, events (reports, acks, pushes, in order), pageTopLevel, expectedTexts} to
// final finalTests/Fixtures/BreakNotesReplay/<S>.json under FF_RECORD=1; otherwise it compares with the committed file. Swift then
// replays the recording through the real report applier and writer (final finalTests/Tier1/BreakNotesReplayTests.swift, P-B2).
//
// Recordings are deterministic: every `temp-<uuid>` is renamed `temp-1`, `temp-2`, … in order of first appearance; report numbers
// start at 1 in each test (the outbox is reset); no timestamps or session tokens are stored.
//
// Every run also asserts, on the page (a): every text the scenario typed is still in the page's document.
//
// The random walk (seeds 1–20 x 200 steps over the same operations, with random acknowledgement delays and lost acknowledgements)
// keeps SHADOW rows that copy Swift's apply rules and asserts that the page's blocks equal the shadow rows after every step. Since
// plan v2 F1 (review #24) the shadow places an insert whose anchor has no row (an unresolved temp id, or a real id with neither a row
// nor a tombstone) as Swift's `unanchoredReplacement` does, unzoomed: directly before its following neighbour (`beforeBlockId`) when
// that is a body row, after the neighbour's tombstone predecessor when the neighbour was deleted, otherwise directly before the first
// Notes/Bibliography heading after the last body heading, otherwise at the end. Two cases check that rule: an insert anchored on a temp
// id Swift never saw ("temp-never") that keeps its neighbour lands where the page has it (no difference), and the same insert
// without its neighbour (must-fail) lands before Notes, which the comparison reports.
//
// What guards what (review #23). The web side of B1 and R1 (the Notes push keeping a user block; the re-tag after a whole-document
// write) is guarded HERE and only here among the replay tests: by (a) (every typed text is still on the page) and by the drift check
// (each scenario's reports are compared with its committed recording; a web change that alters them fails). B1 and R1 also have
// their own unit tests (rebuild-unnamed-user-blocks.test.ts, retag-whole-document-write.test.ts). The walk guards the page against
// the shadow's COPY of Swift's rules, so a change to those rules in Swift must be copied into the shadow or the walk proves nothing
// about it. The Swift replay (final finalTests/Tier1/BreakNotesReplayTests.swift) replays the frozen recordings through the REAL
// Swift intake: it guards Swift's side (B2's alignment, F1's placement, the writer), never a web regression.

import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { defaultValueCtx, Editor, editorViewCtx, rootCtx } from '@milkdown/kit/core';
import { history } from '@milkdown/kit/plugin/history';
import { commonmark } from '@milkdown/kit/preset/commonmark';
import { gfm } from '@milkdown/kit/preset/gfm';
import { redo, undo } from '@milkdown/kit/prose/history';
import { Fragment, Slice } from '@milkdown/kit/prose/model';
import { TextSelection } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it } from 'vitest';
import {
  ackReportsApi,
  getContent,
  getContentForWholeWrite,
  setContentWithBlockIds,
  syncBlockIds,
} from '../api-content';
import { bibliographyEndMarkerPlugin } from '../bibliography-end-marker-plugin';
import { bibliographyPlugin } from '../bibliography-plugin';
import {
  alignTopLevelIds,
  blockIdPlugin,
  getAllBlockIds,
  isBlockType,
  resetBlockIdState,
  setBlockIdZoomMode,
} from '../block-id-plugin';
import {
  type BlockChanges,
  blockMarkdownFragment,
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
import { applyBreakCommand } from '../slash-commands';
import type { ExpectedBlockMeta } from '../types';
import { isTypingPushHeld } from '../undo-coordinator';

// === The golden (written by Swift) ===

interface GoldenRow {
  id: string;
  blockType: string;
  headingLevel?: number | null;
  textContent: string;
  fragment: string;
  sortOrder: number;
  isNotes: boolean;
  isBibliography: boolean;
  isPseudoSection: boolean;
}

interface GoldenPush {
  markdown: string;
  blockIds: string[];
  bibBoundaryIndex?: number | null;
  bibBoundaryEndIndex?: number | null;
  expected: ExpectedBlockMeta[];
  managedBlockIds: string[];
  rows: GoldenRow[];
}

interface GoldenFile {
  g1: GoldenPush;
  g2: GoldenPush;
}

type GoldenKey = 'g1' | 'g2';

const HERE = dirname(fileURLToPath(import.meta.url));
const GOLDEN_PATH = process.env.FF_BREAK_NOTES_GOLDEN ?? join(HERE, 'fixtures', 'break-notes-golden.json');
const RECORD_DIR =
  process.env.FF_RECORD_DIR ?? join(HERE, '..', '..', '..', '..', 'final finalTests', 'Fixtures', 'BreakNotesReplay');
const RECORDING = process.env.FF_RECORD === '1';

function loadGolden(): GoldenFile {
  let raw: string;
  try {
    raw = readFileSync(GOLDEN_PATH, 'utf8');
  } catch {
    throw new Error(
      `golden missing at ${GOLDEN_PATH} — run final finalTests/BreakNotesGoldenTests first (it writes the file), then this test`
    );
  }
  return JSON.parse(raw) as GoldenFile;
}

// === Recording ===

type ReplayEvent =
  | { kind: 'report'; es: number; changes: BlockChanges }
  | { kind: 'ack'; through: number; idMapping: Record<string, string> }
  | { kind: 'push'; golden: GoldenKey; preserveUserBlocks: boolean; expectedOverride?: ExpectedBlockMeta[] }
  // t-c51215b8 (R1, S15): a whole-document write. Swift parses `markdown` and rewrites every row (`replaceBlocks`), then maps
  // `ids` (the page's re-tag list, `w-<n>` for each non-heading row) onto the ids its own write gave, in alignment order.
  | { kind: 'wholeWrite'; markdown: string; ids: string[] };

interface PageBlock {
  id: string;
  type: string;
  text: string;
}

interface Recording {
  scenario: string;
  goldenKey: GoldenKey;
  events: ReplayEvent[];
  pageTopLevel: PageBlock[];
  expectedTexts: string[];
}

/** Renames every `temp-<uuid>` to `temp-1`, `temp-2`, … in order of first appearance (the recording's only run-time minted value). */
function normalise(recording: Recording): Recording {
  const names = new Map<string, string>();
  const text = JSON.stringify(recording).replace(/temp-[0-9a-fA-F-]{8,}/g, (match) => {
    let name = names.get(match);
    if (!name) {
      name = `temp-${names.size + 1}`;
      names.set(match, name);
    }
    return name;
  });
  return JSON.parse(text) as Recording;
}

function saveOrCompare(recording: Recording): void {
  const normalised = normalise(recording);
  const path = join(RECORD_DIR, `${recording.scenario}.json`);
  const body = `${JSON.stringify(normalised, null, 2)}\n`;
  if (RECORDING) {
    mkdirSync(RECORD_DIR, { recursive: true });
    writeFileSync(path, body);
    return;
  }
  let committed: string;
  try {
    committed = readFileSync(path, 'utf8');
  } catch {
    throw new Error(`recording missing at ${path} — record with FF_RECORD=1`);
  }
  expect(body, 'recorded reports drifted — re-record with FF_RECORD=1').toBe(committed);
}

// === The page ===

let editor: Editor | null = null;
let events: ReplayEvent[] = [];
/** Reports posted and not yet acknowledged by the test's "Swift" (es → changes). */
const unacked = new Map<number, BlockChanges>();
/** Every report the page posted, in order (the shadow reads it). */
let postedLog: Array<{ es: number; changes: BlockChanges }> = [];
/** What Swift's rows hold: every report is applied the moment the page posts it (Swift takes it in at once). */
let shadowRows: Shadow | null = null;

function currentShadow(): Shadow {
  expect(shadowRows, 'the shadow rows exist (captureReports ran)').not.toBeNull();
  return shadowRows as Shadow;
}

function captureReports(golden: GoldenFile, transform?: (changes: BlockChanges) => BlockChanges): void {
  events = [];
  unacked.clear();
  postedLog = [];
  shadowRows = new Shadow(golden.g1);
  __resetReportOutboxForTest({
    enabled: true,
    intervalMs: 0,
    repost: false,
    poster: (body) => {
      if (body.repost === true) return true;
      const es = body.es as number;
      const changes = JSON.parse(body.json as string) as BlockChanges;
      events.push({ kind: 'report', es, changes });
      unacked.set(es, changes);
      postedLog.push({ es, changes });
      shadowRows?.apply(es, transform ? transform(changes) : changes);
      return true;
    },
  });
  // As main.ts's import of api-content.ts sets it (the reset above put a probe that never holds): no report while sync is paused
  // (a push not yet unpaused) or the typing is held back.
  setReportHoldProbe(() => isSyncPaused() || isTypingPushHeld());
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

/** Swift's push: the arguments ContentView+FootnoteHandlers.swift passes (the load of the book omits `preserveUserBlocks`). */
async function push(
  golden: GoldenFile,
  key: GoldenKey,
  preserveUserBlocks: boolean,
  expectedOverride?: ExpectedBlockMeta[]
): Promise<void> {
  const g = golden[key];
  events.push({ kind: 'push', golden: key, preserveUserBlocks, ...(expectedOverride ? { expectedOverride } : {}) });
  setContentWithBlockIds(g.markdown, g.blockIds, {
    cursorBoundary: g.bibBoundaryIndex ?? undefined,
    cursorBoundaryEnd: g.bibBoundaryEndIndex ?? undefined,
    expected: expectedOverride ?? (g.expected.length > 0 ? g.expected : undefined),
    managedBlockIds: g.managedBlockIds,
    preserveUserBlocks,
  });
  await waitForRAF();
  settle();
}

/**
 * Swift's Notes rebuild push (ContentView+FootnoteHandlers.swift, `preserveUserBlocks: true`): the rows rewrite their Notes to G2's
 * (the shadow does what Swift's Notes rewrite does), and the push is built from the rows as Swift reads them after its flush — every
 * row with a non-empty fragment, in order (`BlockParser.alignmentPairs` skips the empty ones), the managed set and `expected` of G2
 * for G2's rows, `{blockType, nonEmpty}` for the rows the page made. A static G2 would name none of the rows the page's inserts made,
 * and the merge drops a node whose real id the push does not name (it reads as deleted from the database); Swift's push names them.
 */
async function pushNotes(golden: GoldenFile): Promise<void> {
  const g2 = golden.g2;
  const rows = currentShadow();
  rows.rewriteManaged(g2);
  const visible = rows.rows.filter((r) => r.fragment.trim().length > 0);
  const terminator = '<!-- ::auto-bibliography-end:: -->';
  let markdown = visible.map((r) => r.fragment).join('\n\n');
  if (g2.markdown.trimEnd().endsWith(terminator)) markdown += `\n\n${terminator}`;
  const g2Expected = new Map(g2.blockIds.map((id, i) => [id, g2.expected[i]] as const));
  const expected =
    g2.expected.length > 0
      ? visible.map((r) => g2Expected.get(r.id) ?? { blockType: r.blockType, nonEmpty: r.text.trim().length > 0 })
      : undefined;
  const bibIds = new Set(g2.rows.filter((r) => r.isBibliography).map((r) => r.id));
  const firstBib = visible.findIndex((r) => bibIds.has(r.id));
  events.push({ kind: 'push', golden: 'g2', preserveUserBlocks: true });
  setContentWithBlockIds(
    markdown,
    visible.map((r) => r.id),
    {
      cursorBoundary: firstBib >= 0 ? firstBib : undefined,
      cursorBoundaryEnd: firstBib >= 0 ? visible.length : undefined,
      expected,
      managedBlockIds: g2.managedBlockIds,
      preserveUserBlocks: true,
    }
  );
  await waitForRAF();
  settle();
}

/**
 * t-c51215b8 (R1, S15): Swift's whole-document write, as the idle backup, Save Version and export make it
 * (`flushLiveContentToDatabase`): it reads the page's text (`getContentForWholeWrite`, which records the read), rewrites every row (`replaceBlocks`: a heading keeps its
 * id by title, every other row gets a fresh id, here `w-<n>`; an empty paragraph is stored as `<br />`), then pushes the new ids
 * (`pushBlockIds` → `syncBlockIds(ids, false, expected, { wholeDocumentWrite, readToken })`). `between` runs after the read and before the re-tag (what the user does
 * in that window). The shadow rows become the written rows.
 */
async function wholeDocumentWrite(view: EditorView, between?: () => void): Promise<void> {
  settle();
  const shadow = currentShadow();
  const { markdown, token } = getContentForWholeWrite();
  const pageIds = getAllBlockIds();
  const ids: string[] = [];
  const expected: ExpectedBlockMeta[] = [];
  const rows: ShadowRow[] = [];
  const managed = new Set<string>();
  let fresh = 0;
  view.state.doc.forEach((node, offset) => {
    if (!isBlockType(node)) return;
    const oldId = pageIds.get(offset) ?? '';
    const resolved = shadow.tempMap.get(oldId) ?? oldId;
    const id = node.type.name === 'heading' ? resolved : `w-${++fresh}`;
    const blank = node.type.name === 'paragraph' && node.textContent.trim().length === 0;
    ids.push(id);
    expected.push({ blockType: node.type.name, nonEmpty: node.textContent.trim().length > 0 });
    rows.push({
      id,
      text: blank ? '<br />' : node.textContent,
      fragment: blank ? '<br />' : blockMarkdownFragment(node),
      blockType: node.type.name,
      reported: false,
    });
    if (shadow.managed.has(resolved)) managed.add(id);
  });
  shadow.rows = rows;
  shadow.managed.clear();
  for (const id of managed) shadow.managed.add(id);
  events.push({ kind: 'wholeWrite', markdown, ids });
  between?.();
  syncBlockIds(ids, false, expected, { wholeDocumentWrite: true, readToken: token });
  await waitForRAF();
  settle();
}

/** The debounce and the post, at once: the batch the page would post at its next settle. */
function settle(): void {
  flushPendingBlockChanges();
  flushReportsNow();
}

/** Swift's acknowledgement of every report up to `through` that is still unacknowledged, minting perm-<es>-<k> for each insert. */
function ack(through: number, skip: ReadonlySet<number> = new Set()): void {
  const idMapping: Record<string, string> = {};
  let any = false;
  for (const [es, changes] of [...unacked.entries()].sort((a, b) => a[0] - b[0])) {
    if (es > through || skip.has(es)) continue;
    changes.inserts.forEach((insert, k) => {
      idMapping[insert.tempId] = `perm-${es}-${k + 1}`;
    });
    unacked.delete(es);
    any = true;
  }
  if (!any) return;
  events.push({ kind: 'ack', through, idMapping });
  ackReportsApi({ session: reportSession(), through, idMapping });
}

function lastEs(): number {
  return postedLog.length > 0 ? postedLog[postedLog.length - 1].es : 0;
}

function ackAll(): void {
  ack(lastEs());
}

/** The page's top-level BLOCKS, the nodes that carry a row id (`isBlockType`): the auto-bibliography end marker and the other marker
 * atoms are not blocks, have no row (Swift's `assembleMarkdownForEditor` writes the end marker itself and `alignmentPairs` gives it no
 * id), and are left out, exactly as the id alignment leaves them out. */
function topLevel(view: EditorView): PageBlock[] {
  const ids = getAllBlockIds();
  const out: PageBlock[] = [];
  view.state.doc.forEach((node, offset) => {
    if (!isBlockType(node)) return;
    out.push({ id: ids.get(offset) ?? '(none)', type: node.type.name, text: node.textContent });
  });
  return out;
}

function indexOfText(view: EditorView, text: string): number {
  let found = -1;
  view.state.doc.forEach((node, _offset, index) => {
    if (found < 0 && node.textContent.includes(text)) found = index;
  });
  expect(found, `a block holding "${text}"`).toBeGreaterThanOrEqual(0);
  return found;
}

function range(view: EditorView, index: number): { from: number; to: number } {
  let r: { from: number; to: number } | undefined;
  view.state.doc.forEach((node, offset, i) => {
    if (i === index) r = { from: offset, to: offset + node.nodeSize };
  });
  expect(r, `block ${index} exists`).toBeDefined();
  return r as { from: number; to: number };
}

function caretAt(view: EditorView, pos: number): void {
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
}

function key(view: EditorView, name: string): boolean {
  const event = new KeyboardEvent('keydown', { key: name, bubbles: true, cancelable: true });
  return view.someProp('handleKeyDown', (f) => f(view, event)) === true;
}

function typeText(view: EditorView, text: string): void {
  view.dispatch(view.state.tr.insertText(text));
}

// === Steps (each one user action, then the settle) ===

function typeAtStart(view: EditorView, index: number, text: string): void {
  caretAt(view, range(view, index).from + 1);
  typeText(view, text);
  settle();
}

function enterAtEndThenType(view: EditorView, index: number, text: string): void {
  caretAt(view, range(view, index).to - 1);
  key(view, 'Enter');
  settle();
  typeText(view, text);
  settle();
}

/** The user's `/break` + Return between block `index` and the next: Return at its end, type "/break", the command runs. */
function breakAfter(view: EditorView, index: number): void {
  caretAt(view, range(view, index).to - 1);
  key(view, 'Enter');
  typeText(view, '/break');
  const from = view.state.selection.from;
  applyBreakCommand(view, (editor as Editor).ctx, from - '/break'.length, from);
  settle();
}

function backspaceAtStart(view: EditorView, index: number): void {
  caretAt(view, range(view, index).from + 1);
  key(view, 'Backspace');
  settle();
}

/** Paste of two paragraphs at the start of block `index` (the slice a paste of "one\n\ntwo" parses to: open at both ends). */
function pasteTwoAtStart(view: EditorView, index: number, one: string, two: string): void {
  caretAt(view, range(view, index).from + 1);
  const schema = view.state.schema;
  const slice = new Slice(
    Fragment.from([
      schema.nodes.paragraph.create(null, schema.text(one)),
      schema.nodes.paragraph.create(null, schema.text(two)),
    ]),
    1,
    1
  );
  view.dispatch(view.state.tr.replaceSelection(slice));
  settle();
}

function undoStep(view: EditorView): void {
  undo(view.state, view.dispatch);
  settle();
}

function redoStep(view: EditorView): void {
  redo(view.state, view.dispatch);
  settle();
}

/** (a): every text the scenario typed is still in the page's document. */
function assertTextsOnPage(view: EditorView, texts: readonly string[]): void {
  const all = view.state.doc.textContent;
  for (const text of texts) {
    expect(all.includes(text), `(a) the page lost "${text}"; page blocks: ${JSON.stringify(topLevel(view))}`).toBe(
      true
    );
  }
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

// === The scenarios ===

interface ScenarioContext {
  view: EditorView;
  golden: GoldenFile;
  texts: string[];
}

async function runScenario(
  name: string,
  body: (context: ScenarioContext) => Promise<void> | void,
  options: { loadExpected?: (golden: GoldenFile) => ExpectedBlockMeta[] | undefined } = {}
): Promise<void> {
  const golden = loadGolden();
  const view = await makeEditor();
  captureReports(golden);
  await push(golden, 'g1', false, options.loadExpected?.(golden));
  ackAll();
  const context: ScenarioContext = { view, golden, texts: [] };
  await body(context);
  // Saved (or compared) before (a) is asserted, so a scenario that loses text on the page is still recorded for the Swift replay.
  saveOrCompare({
    scenario: name,
    goldenKey: 'g1',
    events,
    pageTopLevel: topLevel(view),
    expectedTexts: context.texts,
  });
  assertTextsOnPage(view, context.texts);
}

describe('break + Notes: the page reports recorded for the Swift replay (break-zoom-notes P-B1)', () => {
  it('S1: typing at the start of P3, the paragraph right after the first break', async () => {
    await runScenario('S1', ({ view, texts }) => {
      texts.push('S1 typed at start. ');
      typeAtStart(view, indexOfText(view, 'P3 follows'), 'S1 typed at start. ');
      ackAll();
    });
  });

  it('S2: Return at the end of P2 (just before the first break), then typing', async () => {
    await runScenario('S2', ({ view, texts }) => {
      texts.push('S2 new paragraph after P2.');
      enterAtEndThenType(view, indexOfText(view, 'P2 closes'), 'S2 new paragraph after P2.');
      ackAll();
    });
  });

  it('S3: /break between P4 and P5, then typing in P5', async () => {
    await runScenario('S3', ({ view, texts }) => {
      breakAfter(view, indexOfText(view, 'P4 is the middle'));
      ackAll();
      texts.push('S3 typed after the new break. ');
      typeAtStart(view, indexOfText(view, 'P5 ends'), 'S3 typed after the new break. ');
      ackAll();
    });
  });

  it('S4: Backspace at the start of P3 (right after the first break)', async () => {
    await runScenario('S4', ({ view, texts }) => {
      texts.push('P3 follows the first break');
      backspaceAtStart(view, indexOfText(view, 'P3 follows'));
      ackAll();
      texts.push('S4 typed after the backspace. ');
      typeAtStart(view, indexOfText(view, 'P3 follows'), 'S4 typed after the backspace. ');
      ackAll();
    });
  });

  it('S5: pasting two paragraphs right after a break', async () => {
    await runScenario('S5', ({ view, texts }) => {
      texts.push('S5 pasted one.', 'S5 pasted two.');
      pasteTwoAtStart(view, indexOfText(view, 'P3 follows'), 'S5 pasted one.', 'S5 pasted two.');
      ackAll();
    });
  });

  it('S6: the Notes push (G2, preserveUserBlocks) while a report with typing in P3 is unacknowledged', async () => {
    await runScenario('S6', async ({ view, golden, texts }) => {
      texts.push('S6 typed before the push. ');
      typeAtStart(view, indexOfText(view, 'P3 follows'), 'S6 typed before the push. ');
      // No acknowledgement yet: the push lands while that report is still in the outbox.
      await pushNotes(golden);
      ackAll();
      texts.push('S6 typed after the push. ');
      typeAtStart(view, indexOfText(view, 'P3 follows'), 'S6 typed after the push. ');
      ackAll();
    });
  });

  it('S7: the Notes push (G2, preserveUserBlocks) with everything acknowledged', async () => {
    await runScenario('S7', async ({ view, golden, texts }) => {
      texts.push('S7 new paragraph after P3.');
      enterAtEndThenType(view, indexOfText(view, 'P3 follows'), 'S7 new paragraph after P3.');
      ackAll();
      await pushNotes(golden);
      ackAll();
      texts.push('S7 typed after the push.');
      enterAtEndThenType(view, indexOfText(view, 'S7 new paragraph'), 'S7 typed after the push.');
      ackAll();
    });
  });

  it('S8: a withheld id (the load mismatches expectedBlocks at a slot), typing in the withheld node, Return after it', async () => {
    let withheldIndex = -1;
    await runScenario(
      'S8',
      ({ view, golden, texts }) => {
        const g1 = golden.g1;
        const expected = withholdingExpected(g1);
        const aligned = alignTopLevelIds(g1.blockIds, view.state.doc, expected);
        expect(aligned.mismatches.length, 'premise: the load withheld at least one id').toBeGreaterThan(0);
        withheldIndex = topLevelIndexOfOffset(view, aligned.mismatches[0].offset);
        const node = view.state.doc.child(withheldIndex);
        if (node.isTextblock) {
          texts.push('S8 typed in the withheld block.');
          caretAt(view, range(view, withheldIndex).to - 1);
          typeText(view, 'S8 typed in the withheld block.');
          settle();
          ackAll();
        }
        texts.push('S8 new paragraph after the withheld block.');
        enterAtEndThenType(view, withheldIndex, 'S8 new paragraph after the withheld block.');
        ackAll();
      },
      { loadExpected: (golden) => withholdingExpected(golden.g1) }
    );
  });

  it('S9: Cmd-Z and Cmd-Shift-Z of the /break of S3', async () => {
    await runScenario('S9', ({ view, texts }) => {
      breakAfter(view, indexOfText(view, 'P4 is the middle'));
      ackAll();
      undoStep(view);
      ackAll();
      redoStep(view);
      ackAll();
      texts.push('S9 typed after the redo. ');
      typeAtStart(view, indexOfText(view, 'P5 ends'), 'S9 typed after the redo. ');
      ackAll();
    });
  });

  it('S10: a late acknowledgement (report k acknowledged only after report k+1 was sent)', async () => {
    await runScenario('S10', ({ view, texts }) => {
      caretAt(view, range(view, indexOfText(view, 'P2 closes')).to - 1);
      key(view, 'Enter');
      settle(); // report k: the insert, not acknowledged yet
      texts.push('S10 typed into the new paragraph.');
      typeText(view, 'S10 typed into the new paragraph.');
      settle(); // report k+1: names the insert by its temp id
      ackAll(); // both acknowledged at once, after k+1 was sent
      texts.push('S10 more.');
      typeText(view, ' S10 more.');
      settle();
      ackAll();
    });
  });

  it("S11: a lost acknowledgement (k never acknowledged; the next step anchors on k's insert)", async () => {
    await runScenario('S11', ({ view, texts }) => {
      texts.push('S11 first new paragraph.');
      enterAtEndThenType(view, indexOfText(view, 'P2 closes'), 'S11 first new paragraph.');
      const lost = new Set(postedLog.map((p) => p.es));
      texts.push('S11 second new paragraph.');
      enterAtEndThenType(view, indexOfText(view, 'S11 first new'), 'S11 second new paragraph.');
      ack(lastEs(), lost); // the first step's reports are never acknowledged
    });
  });

  // S12–S14 (diagnosis round): a paragraph whose saved row is EMPTY when Swift reads the rows for a Notes push. Swift's push names
  // only rows with a non-empty fragment (`alignmentPairs`), and `pushPreservingUserBlocks`'s `isOldManaged` reads a real id that the
  // push does not name as "deleted from the database by this rebuild" (api-content.ts, `managed = !id.startsWith('temp-')`); its
  // pending-typing override applies only to ids the push names.

  it('S12: Return after P3 (saved as an empty row, acknowledged), typing that reaches the page after Swift read the rows, a Notes push', async () => {
    await runScenario('S12', async ({ view, golden, texts }) => {
      caretAt(view, range(view, indexOfText(view, 'P3 follows')).to - 1);
      key(view, 'Enter');
      settle();
      ackAll();
      // The first words typed into the new paragraph are on the page, not yet reported, when the push built from the rows lands.
      texts.push('S12 typed into the new paragraph.');
      typeText(view, 'S12 typed into the new paragraph.');
      await pushNotes(golden);
      ackAll();
    });
  });

  it('S13: typing into the empty line saved as <br /> (its id withheld at load, its new row empty and acknowledged), then a Notes push', async () => {
    await runScenario('S13', async ({ view, golden, texts }) => {
      // Any edit makes the page report the withheld empty line as a new (empty) block; Swift acknowledges it.
      typeAtStart(view, indexOfText(view, 'P1 opens'), 'S13 edit. ');
      ackAll();
      const emptyLine = indexOfText(view, 'P6 opens') + 1;
      expect(view.state.doc.child(emptyLine).textContent, 'premise: the empty line saved as <br /> follows P6').toBe(
        ''
      );
      caretAt(view, range(view, emptyLine).from + 1);
      texts.push('S13 typed into the empty line.');
      typeText(view, 'S13 typed into the empty line.');
      await pushNotes(golden);
      ackAll();
    });
  });

  it('S14 (control for S12): the same typing reported and saved before Swift reads the rows for the Notes push', async () => {
    await runScenario('S14', async ({ view, golden, texts }) => {
      caretAt(view, range(view, indexOfText(view, 'P3 follows')).to - 1);
      key(view, 'Enter');
      settle();
      ackAll();
      texts.push('S14 typed into the new paragraph.');
      typeText(view, 'S14 typed into the new paragraph.');
      settle(); // reported, and applied by Swift before its read
      await pushNotes(golden);
      ackAll();
    });
  });
  // Feedback round (t-c51215b8): the user's book had TWO breaks under one level-2 heading. Typing after each break, a new paragraph
  // after the second, then a new paragraph after the first break's paragraph whose words are on the page and not yet reported when
  // the Notes push (the footnote's rebuild, G2) lands. Every paragraph stays on the page and in the replayed rows, in order; both
  // breaks stay under the chapter, before the next chapter and before Notes, and the page's Markdown reads the same order.
  it('S16: two breaks under one heading: typing after each, a new paragraph after each, typing while the Notes push is built', async () => {
    await runScenario('S16', async ({ view, golden, texts }) => {
      texts.push('S16 after the first break. ');
      typeAtStart(view, indexOfText(view, 'P3 follows'), 'S16 after the first break. ');
      texts.push('S16 after the second break. ');
      typeAtStart(view, indexOfText(view, 'P6 opens'), 'S16 after the second break. ');
      texts.push('S16 new paragraph after the second break.');
      enterAtEndThenType(view, indexOfText(view, 'P6 opens'), 'S16 new paragraph after the second break.');
      ackAll();
      caretAt(view, range(view, indexOfText(view, 'P3 follows')).to - 1);
      key(view, 'Enter');
      settle();
      ackAll();
      texts.push('S16 typed while the Notes push was built.');
      typeText(view, 'S16 typed while the Notes push was built.');
      await pushNotes(golden);
      ackAll();

      const order = [
        'Impact on Language',
        'P2 closes',
        '§',
        'S16 after the first break. P3 follows',
        'S16 typed while the Notes push was built.',
        'P5 ends',
        '§',
        'S16 after the second break. P6 opens',
        'S16 new paragraph after the second break.',
        'Recognition',
        'Notes',
      ];
      const page = topLevel(view).map((b) => (b.type === 'section_break' ? '§' : b.text));
      // Each line is looked for after the one before it (the breaks are two equal "§" lines).
      let from = 0;
      const positions = order.map((text) => {
        const found = page.findIndex((line, k) => k >= from && line.startsWith(text));
        from = found + 1;
        return found;
      });
      expect(
        positions.every((p) => p >= 0),
        `the page is out of order or misses a line: ${JSON.stringify(page)}`
      ).toBe(true);
      expect(page.filter((line) => line === '§').length, 'the page does not hold exactly two breaks').toBe(2);

      const markdown = getContent();
      const mdOrder = [
        '## Impact on Language',
        '<!-- ::break:: -->',
        'S16 after the first break. P3 follows',
        'S16 typed while the Notes push was built.',
        'S16 after the second break. P6 opens',
        'S16 new paragraph after the second break.',
        '# Recognition',
        '# Notes',
      ].map((text) => markdown.indexOf(text));
      expect(
        mdOrder.every((p) => p >= 0),
        'a line is missing from the Markdown text'
      ).toBe(true);
      expect(
        [...mdOrder].sort((a, b) => a - b),
        'the Markdown text is out of order'
      ).toEqual(mdOrder);
      expect(markdown.split('<!-- ::break:: -->').length - 1, 'the Markdown text does not hold two breaks').toBe(2);
    });
  });

  it('S15: a whole-document write gives the rows fresh ids, a block emptied meanwhile keeps its new id, typing into it, a Notes push', async () => {
    await runScenario('S15', async ({ view, golden, texts }) => {
      // P4 is emptied after the write read the page and before the re-tag: the rows hold P4's old text under a fresh id. The re-tag
      // (review fix 2) carries P4 from the read to the page: it takes its new id and its blank text goes out as an update.
      await wholeDocumentWrite(view, () => {
        const p4 = range(view, indexOfText(view, 'P4 is the middle'));
        view.dispatch(view.state.tr.delete(p4.from + 1, p4.to - 1));
      });
      ackAll();
      const p4Index = indexOfText(view, 'P3 follows') + 1;
      expect(view.state.doc.child(p4Index).textContent, 'premise: the emptied P4 follows P3').toBe('');
      caretAt(view, range(view, p4Index).from + 1);
      texts.push('S15 typed into the emptied block.');
      typeText(view, 'S15 typed into the emptied block.');
      settle();
      ackAll();
      await pushNotes(golden);
      ackAll();
    });
  });
});

/** The load's `expected` for S8: the golden's, and when that withholds nothing, the `<br />` slot (else a break slot) marked as a
 * non-blank paragraph, as a row whose saved text is not blank would describe it. */
function withholdingExpected(g1: GoldenPush): ExpectedBlockMeta[] {
  const base: ExpectedBlockMeta[] =
    g1.expected.length > 0
      ? g1.expected.map((m) => ({ ...m }))
      : g1.rows.map((r) => ({ blockType: r.blockType, nonEmpty: r.textContent.trim().length > 0 }));
  const brIndex = g1.rows.findIndex((r) => r.fragment.trim() === '<br />');
  const slot = brIndex >= 0 ? g1.blockIds.indexOf(g1.rows[brIndex].id) : -1;
  if (slot >= 0) {
    base[slot] = { blockType: 'paragraph', nonEmpty: true };
    return base;
  }
  const breakSlot = g1.rows.findIndex((r) => r.isPseudoSection);
  if (breakSlot >= 0) base[g1.blockIds.indexOf(g1.rows[breakSlot].id)] = { blockType: 'paragraph', nonEmpty: true };
  return base;
}

function topLevelIndexOfOffset(view: EditorView, offset: number): number {
  let found = -1;
  view.state.doc.forEach((_node, nodeOffset, index) => {
    if (nodeOffset === offset) found = index;
  });
  return found;
}

// === The shadow (Swift's apply rules as the plan states them) and the random walk ===

interface ShadowRow {
  id: string;
  text: string;
  fragment: string;
  blockType: string;
  /** The text came from a report (the golden's textContent is Swift's, which need not equal the page node's textContent). */
  reported: boolean;
}

function rowsOf(golden: GoldenPush, filter: (r: GoldenRow) => boolean = () => true): ShadowRow[] {
  return golden.rows
    .filter(filter)
    .map((r) => ({ id: r.id, text: r.textContent, fragment: r.fragment, blockType: r.blockType, reported: false }));
}

class Shadow {
  rows: ShadowRow[];
  /** temp id → the id Swift minted for its insert (Swift knows every insert it applied, acknowledged or not). */
  readonly tempMap = new Map<string, string>();
  /** deleted id → the id of the row that was before it (Swift's tombstone lookup walks this). */
  readonly tombstones = new Map<string, string | null>();
  /** Inserts placed by the F1 rule (their anchor had no row), for the walk's failure detail. */
  readonly unanchored: string[] = [];
  readonly managed: Set<string>;

  constructor(golden: GoldenPush) {
    this.rows = rowsOf(golden);
    this.managed = new Set(golden.managedBlockIds);
  }

  private resolve(id: string): string {
    return this.tempMap.get(id) ?? id;
  }

  private indexOf(id: string): number {
    return this.rows.findIndex((r) => r.id === id);
  }

  /** The row an insert anchored on `afterId` goes after: the row itself, or (deleted) its tombstone chain. undefined: none. */
  private anchorIndex(afterId: string): number | undefined {
    let current: string | null | undefined = afterId;
    const seen = new Set<string>();
    while (current && !seen.has(current)) {
      seen.add(current);
      const index = this.indexOf(current);
      if (index >= 0) return index;
      if (!this.tombstones.has(current)) return undefined;
      current = this.tombstones.get(current);
    }
    return current === null ? -1 : undefined; // null: the deleted row was the first one (insert at the start)
  }

  apply(es: number, changes: BlockChanges): void {
    for (const raw of changes.deletes) {
      const id = this.resolve(raw);
      const index = this.indexOf(id);
      if (index < 0) continue;
      this.tombstones.set(id, index > 0 ? this.rows[index - 1].id : null);
      this.rows.splice(index, 1);
    }
    changes.inserts.forEach((insert, k) => {
      const id = `perm-${es}-${k + 1}`;
      this.tempMap.set(insert.tempId, id);
      const row: ShadowRow = {
        id,
        text: insert.textContent,
        fragment: insert.markdownFragment,
        blockType: insert.blockType,
        reported: true,
      };
      if (insert.atDocumentStart) {
        this.rows.unshift(row);
        return;
      }
      if (insert.afterBlockId) {
        const after = this.resolve(insert.afterBlockId);
        const index = after.startsWith('temp-') ? undefined : this.anchorIndex(after);
        if (index !== undefined) {
          this.rows.splice(index + 1, 0, row);
          return;
        }
        this.placeUnanchored(row, insert); // an unresolved temp anchor, or a real one with no row and no tombstone
        return;
      }
      if (insert.beforeBlockId) {
        const before = this.resolve(insert.beforeBlockId);
        const index = this.indexOf(before);
        if (index >= 0) {
          this.rows.splice(index, 0, row);
          return;
        }
        const substitute = before.startsWith('temp-') ? undefined : this.anchorIndex(before);
        if (substitute !== undefined) {
          this.rows.splice(substitute + 1, 0, row);
          return;
        }
      }
      this.placeUnanchored(row, insert); // no anchor at all
    });
    for (const update of changes.updates) {
      const index = this.indexOf(this.resolve(update.id));
      if (index < 0) continue;
      if (update.textContent !== undefined) this.rows[index].text = update.textContent;
      if (update.markdownFragment !== undefined) this.rows[index].fragment = update.markdownFragment;
      if (update.blockType !== undefined) this.rows[index].blockType = update.blockType;
      this.rows[index].reported = true;
    }
  }

  /** Plan v2 F1, Swift's `unanchoredReplacement` (not zoomed): by the following neighbour when it is a body row (or, deleted, after
   * its tombstone predecessor); otherwise before the first Notes/Bibliography heading after the last body heading; otherwise last. */
  private placeUnanchored(row: ShadowRow, insert: BlockChanges['inserts'][number]): void {
    this.unanchored.push(insert.tempId);
    const target = this.notesSafeTarget();
    if (insert.afterBlockId && insert.beforeBlockId) {
      const before = this.resolve(insert.beforeBlockId);
      const index = before.startsWith('temp-') ? -1 : this.indexOf(before);
      if (index >= 0) {
        if (!this.managed.has(before) && (target === undefined || index < target)) {
          this.rows.splice(index, 0, row);
          return;
        }
      } else if (!before.startsWith('temp-')) {
        const substitute = this.anchorIndex(before);
        if (substitute !== undefined) {
          this.rows.splice(substitute + 1, 0, row);
          return;
        }
      }
    }
    this.rows.splice(target ?? this.rows.length, 0, row);
  }

  /** Swift's `firstManagedHeadingAfterLastBodyHeading`: section breaks are `section_break` rows, so never body headings here. */
  private notesSafeTarget(): number | undefined {
    let lastBody = -1;
    this.rows.forEach((r, i) => {
      if (r.blockType === 'heading' && !this.managed.has(r.id)) lastBody = i;
    });
    const index = this.rows.findIndex((r, i) => i > lastBody && r.blockType === 'heading' && this.managed.has(r.id));
    return index >= 0 ? index : undefined;
  }

  /** Swift's Notes rewrite before a push: the managed rows become the push's managed rows, where the first managed row was. */
  rewriteManaged(golden: GoldenPush): void {
    const first = this.rows.findIndex((r) => this.managed.has(r.id));
    const body = this.rows.filter((r) => !this.managed.has(r.id));
    const managedRows = rowsOf(golden, (r) => r.isNotes || r.isBibliography);
    const at = first < 0 ? body.length : first;
    this.rows = [...body.slice(0, at), ...managedRows, ...body.slice(at)];
    this.managed.clear();
    for (const id of golden.managedBlockIds) this.managed.add(id);
  }
}

/** A blank row: its fragment is empty or `<br />`, an empty line with no text. Left out of the walk's comparison together with the
 * page's blank paragraph that stands for it (or that has no row): a push leaves out rows with empty fragments, so the page may drop
 * such a node and keep its row. The `<br />` row's own disagreement (its id is withheld at every load, so the page's empty line gets a
 * new empty row and the `<br />` row is never deleted) is real and is reported by the Swift replay, not by the walk. */
function blankRow(r: ShadowRow): boolean {
  const fragment = r.fragment.trim();
  return fragment.length === 0 || fragment === '<br />';
}

/** The first difference between the page's top-level blocks and the shadow rows, in order (blank paragraphs left out on both
 * sides): every block's id (a temp id the page still holds is read through Swift's own temp map), and the text of every row whose
 * text came from a report. Null: none. */
function difference(view: EditorView, shadow: Shadow): string | null {
  const rowById = new Map(shadow.rows.map((r) => [r.id, r] as const));
  const page = topLevel(view)
    .map((b) => ({ id: shadow.tempMap.get(b.id) ?? b.id, type: b.type, text: b.text }))
    .filter((b) => {
      if (b.type !== 'paragraph' || b.text.trim().length > 0) return true;
      const row = rowById.get(b.id);
      return row !== undefined && !blankRow(row); // a blank paragraph whose row has text (an empty footnote definition) is compared
    })
    .map((b) => ({ id: b.id, text: b.text }));
  const rows = shadow.rows.filter((r) => !blankRow(r));
  const length = Math.max(page.length, rows.length);
  for (let i = 0; i < length; i++) {
    const p = page[i];
    const r = rows[i];
    if (!p || !r || p.id !== r.id || (r.reported && p.text.trim() !== r.text.trim())) {
      const row = r ? { id: r.id, text: r.text } : null;
      return `rows and page disagree at index ${i}: rows=${JSON.stringify(row)} page=${JSON.stringify(p ?? null)}`;
    }
  }
  return null;
}

/** A small deterministic generator (mulberry32). */
function rng(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Indexes of the top-level body paragraphs (before the first managed block). */
function bodyParagraphs(view: EditorView, managed: ReadonlySet<string>): number[] {
  const ids = getAllBlockIds();
  const out: number[] = [];
  let inManaged = false;
  view.state.doc.forEach((node, offset, index) => {
    const id = ids.get(offset);
    if (id && managed.has(id)) inManaged = true;
    if (!inManaged && node.type.name === 'paragraph') out.push(index);
  });
  return out;
}

async function walk(seed: number, steps: number, golden: GoldenFile): Promise<{ log: string[]; diff: string | null }> {
  const view = await makeEditor();
  captureReports(golden);
  const shadow = currentShadow();
  await push(golden, 'g1', false);
  ackAll();
  const random = rng(seed);
  const pick = <T>(items: readonly T[]): T => items[Math.floor(random() * items.length)];
  const log: string[] = [];
  const lost = new Set<number>();
  let pushes = 0;
  for (let step = 0; step < steps; step++) {
    const body = bodyParagraphs(view, shadow.managed);
    if (body.length === 0) break;
    const target = pick(body);
    const r = random();
    const label = `t${step}`;
    if (r < 0.25) {
      log.push(`${step}: type at start of ${target}`);
      typeAtStart(view, target, `${label} `);
    } else if (r < 0.45) {
      log.push(`${step}: enter after ${target} + type`);
      enterAtEndThenType(view, target, `${label} new.`);
    } else if (r < 0.55) {
      log.push(`${step}: break after ${target}`);
      breakAfter(view, target);
    } else if (r < 0.65) {
      log.push(`${step}: backspace at start of ${target}`);
      backspaceAtStart(view, target);
    } else if (r < 0.72) {
      log.push(`${step}: paste two at start of ${target}`);
      pasteTwoAtStart(view, target, `${label} one.`, `${label} two.`);
    } else if (r < 0.8) {
      log.push(`${step}: undo`);
      undoStep(view);
    } else if (r < 0.86) {
      log.push(`${step}: redo`);
      redoStep(view);
    } else if (r < 0.89 && pushes < 3) {
      log.push(`${step}: Notes push`);
      pushes += 1;
      await pushNotes(golden);
    } else {
      log.push(`${step}: type at end of ${target}`);
      caretAt(view, range(view, target).to - 1);
      typeText(view, ` ${label}`);
      settle();
    }
    // Random acknowledgement delay: usually now, sometimes later; now and then one is lost for good.
    const a = random();
    if (a < 0.6) ack(lastEs(), lost);
    else if (a < 0.65 && postedLog.length > 0) lost.add(lastEs());
    const diff = difference(view, shadow);
    if (diff) {
      const recent = postedLog.slice(-3).map((p) => `report ${p.es}: ${JSON.stringify(p.changes)}`);
      const rows = shadow.rows.map((row) => ({ id: row.id, text: row.text }));
      const placed = shadow.unanchored.length > 0 ? `\nplaced by the F1 rule: ${shadow.unanchored.join(', ')}` : '';
      const detail = `\npage: ${JSON.stringify(topLevel(view))}\nshadow: ${JSON.stringify(rows)}\n${recent.join('\n')}${placed}`;
      return { log, diff: `${diff} (seed ${seed}, after step ${step})${detail}` };
    }
  }
  return { log, diff: null };
}

describe('break + Notes: random walk against shadow rows (break-zoom-notes P-B1)', () => {
  for (let seed = 1; seed <= 20; seed++) {
    it(`seed ${seed}: 200 steps, the page equals the shadow rows after every step`, async () => {
      const golden = loadGolden();
      const { log, diff } = await walk(seed, 200, golden);
      expect(diff, `page and shadow differ; last steps:\n${log.slice(-8).join('\n')}`).toBeNull();
    }, 60_000);
  }

  it('F1 neighbour: an insert anchored on a temp id Swift never saw ("temp-never") that keeps its neighbour lands where the page has it', async () => {
    const golden = loadGolden();
    const view = await makeEditor();
    // Every report's inserts re-anchored on "temp-never" (an anchor with no row), each keeping its `beforeBlockId`.
    captureReports(golden, (changes) => ({
      ...changes,
      inserts: changes.inserts.map((insert) => ({ ...insert, afterBlockId: 'temp-never', atDocumentStart: undefined })),
    }));
    await push(golden, 'g1', false);
    enterAtEndThenType(view, indexOfText(view, 'P1 opens'), 'Neighbour paragraph.');
    expect(currentShadow().unanchored.length, 'premise: the insert went through the F1 rule').toBeGreaterThan(0);
    expect(
      difference(view, currentShadow()),
      'the F1 neighbour rule did not put the insert before its neighbour'
    ).toBeNull();
  });

  it('must-fail: the same insert without its neighbour goes before Notes (the F1 fallback), and the comparison reports it', async () => {
    const golden = loadGolden();
    const view = await makeEditor();
    captureReports(golden, (changes) => ({
      ...changes,
      inserts: changes.inserts.map((insert) => ({
        ...insert,
        afterBlockId: 'temp-never',
        atDocumentStart: undefined,
        beforeBlockId: undefined,
      })),
    }));
    await push(golden, 'g1', false);
    enterAtEndThenType(view, indexOfText(view, 'P1 opens'), 'Must-fail paragraph.');
    const rows = currentShadow().rows;
    const at = rows.findIndex((r) => r.text === 'Must-fail paragraph.');
    expect(rows[at + 1]?.id, 'the F1 fallback did not put the insert directly before the Notes heading').toBe('g13');
    expect(
      difference(view, currentShadow()),
      'the shadow put the insert before Notes, so the comparison must see it'
    ).not.toBeNull();
  });
});
