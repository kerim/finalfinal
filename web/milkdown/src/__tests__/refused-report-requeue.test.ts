// @vitest-environment jsdom
//
// Round 4c (break-zoom-notes, t-d75f855f; fb4c-diag-E1.md items B and C, fb4b-verdict.md second follow-up ruling).
//   W6 (fix C): a live save reads the page; the user presses Return and types; the page posts that report; Swift writes the rows from the
//      read (a new write epoch) and pushes the ids with the re-tag; the report, taken before the write, is refused whole for its stale
//      epoch. The re-tag skips the new paragraph (its insert was already posted), so before this fix nothing ever sent it again. Now
//      Swift's acknowledgement says the report was refused and the page puts the insert back: it goes out again, exactly once. An
//      acknowledgement of an applied report sends nothing again. Zoomed and unzoomed (R1).
//   W7 (fix B): the zoomed footnote insertion's tail call (`replaceZoomNotesTail`) changes only the mini-Notes, in one transaction: the
//      body text typed after the read stays, the caret does not move, the flagged push still re-tags (no PARITY fallback), and no
//      mini-Notes block is reported as a body row, whether the tail goes in after the push or before it.
//   W8 (round 4d, the third follow-up ruling): a Return typed just before a live save's read, its detection still waiting: the read
//      itself runs the detection and posts the report in the same call, and names a `reportThrough` that covers it. The flagged push
//      gives the new block the read's row id, and the superseded acknowledgement (a plain one), before or after the push, sends no
//      second report of the insert. Zoomed and unzoomed.

import { TextSelection } from '@milkdown/kit/prose/state';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ackReportsApi, getContentForWholeWrite, setContentWithBlockIds, syncBlockIds } from '../api-content';
import { replaceZoomNotesTail } from '../api-zoom-notes';
import { zoomNotesBoundary } from '../block-id-plugin';
import type { BlockChanges } from '../block-sync-plugin';
import { __resetReportOutboxForTest, reportSession } from '../report-outbox';
import type { ExpectedBlockMeta } from '../types';
import { zoomNotesMarkerPlugin } from '../zoom-notes-marker-plugin';
import {
  endOfParagraph,
  heading,
  idsInOrder,
  makeEditor,
  markdownOf,
  type Posted,
  para,
  type Spec,
  sectionBreak,
  sleep,
  typeInto,
  waitForRAF,
} from './editor-first-harness';
import { takePendingAsReport } from './pending-for-test';

const headingMeta: ExpectedBlockMeta = { blockType: 'heading', nonEmpty: true };
const paraMeta: ExpectedBlockMeta = { blockType: 'paragraph', nonEmpty: true };
const breakMeta: ExpectedBlockMeta = { blockType: 'section_break', nonEmpty: false };

const miniNotes: Spec[] = [
  { name: 'zn', md: '<!-- ::zoom-notes:: -->' },
  { name: 'nh', md: '# Notes' },
  { name: 'nd', md: '[^1]: The first note.' },
];
const breakSection: Spec[] = [
  sectionBreak('b1'),
  para('p3', 'P3 follows the first break.'),
  para('p4', 'P4 ends with a third line[^1]'),
  ...miniNotes,
];
const chapter: Spec[] = [heading('h', 1, 'Chapter'), para('p1', 'First paragraph.'), para('p2', 'Second paragraph.')];

/** The reports the page posted (Swift's `blockReport` handler), in order. */
let reports: Array<{ es: number; changes: BlockChanges }> = [];

function captureReports(): void {
  reports = [];
  __resetReportOutboxForTest({
    enabled: true,
    intervalMs: 0,
    repost: false,
    poster: (body) => {
      if (body.repost !== true)
        reports.push({ es: body.es as number, changes: JSON.parse(body.json as string) as BlockChanges });
      return true;
    },
  });
}

async function loadSection(specs: Spec[], ids: string[], zoomMode: boolean): Promise<void> {
  if (zoomMode) setContentWithBlockIds(markdownOf(specs), ids, { zoomMode: true });
  else setContentWithBlockIds(markdownOf(specs), ids);
  await waitForRAF();
  takePendingAsReport();
  await sleep(150);
  reports = [];
  expect(idsInOrder(), 'premise: the page holds the rows ids only').toEqual(ids);
}

/** Return at the end of the paragraph starting with `startsWith`, then `text` typed into the new paragraph (one user edit). */
function returnAndType(view: EditorView, startsWith: string, text: string): void {
  const end = endOfParagraph(view, startsWith);
  const tr = view.state.tr.split(end);
  tr.insertText(text, end + 2);
  view.dispatch(tr);
}

/** The new paragraph's insert as the page reported it: its report number and temp id. */
function reportedInsert(text: string): { es: number; tempId: string } {
  const found = reports.flatMap((r) =>
    r.changes.inserts.filter((i) => i.textContent === text).map((i) => ({ es: r.es, tempId: i.tempId }))
  );
  expect(found.length, `premise: the page posted the insert of "${text}" once`).toBe(1);
  return found[0];
}

const insertsOf = (text: string, fromIndex: number) =>
  reports.slice(fromIndex).flatMap((r) => r.changes.inserts.filter((i) => i.textContent === text));

function parityLines(posted: Posted, warn: ReturnType<typeof vi.spyOn>): string[] {
  const fromBridge = posted.map((p) => String(p.body?.message ?? '')).filter((m) => m.includes('PARITY MISMATCH'));
  const fromConsole = warn.mock.calls.map((call) => String(call[0])).filter((m) => m.includes('PARITY MISMATCH'));
  return [...fromBridge, ...fromConsole];
}

/** The whole-write read, the Return and typing after it, its report posted, then the flagged push. Returns the new paragraph's insert. */
async function liveSaveAcrossAReturn(
  view: EditorView,
  zoomMode: boolean
): Promise<{ es: number; tempId: string; after: number }> {
  const read = getContentForWholeWrite();
  expect(read.zoomed, 'premise: the read is marked as the page is').toBe(zoomMode);
  returnAndType(view, zoomMode ? 'P4 ends' : 'Second paragraph', 'A new paragraph');
  await sleep(150); // the detection's debounce: the report leaves at once (R = 0)
  const posted = reportedInsert('A new paragraph');
  // The rows written from the read got new ids; the push re-tags against the read.
  if (zoomMode) {
    syncBlockIds(['nb1', 'np3', 'np4'], true, [breakMeta, paraMeta, paraMeta], {
      wholeDocumentWrite: true,
      readToken: read.token,
    });
  } else {
    syncBlockIds(['nh', 'np1', 'np2'], false, [headingMeta, paraMeta, paraMeta], {
      wholeDocumentWrite: true,
      readToken: read.token,
    });
  }
  await sleep(150);
  return { ...posted, after: reports.length };
}

describe('round 4c: a refused report is put back (C) and the zoomed footnote insertion changes only the tail (B)', () => {
  afterEach(() => {
    __resetReportOutboxForTest({ enabled: false });
    vi.restoreAllMocks();
  });

  for (const zoomMode of [true, false]) {
    const where = zoomMode ? 'zoomed' : 'unzoomed (R1)';

    it(`W6 (${where}): a Return typed during a live save whose report was refused is sent again, exactly once`, async () => {
      const { view } = await makeEditor([zoomNotesMarkerPlugin]);
      captureReports();
      if (zoomMode) await loadSection(breakSection, ['b1', 'p3', 'p4'], true);
      else await loadSection(chapter, ['h', 'p1', 'p2'], false);
      const { es, tempId, after } = await liveSaveAcrossAReturn(view, zoomMode);
      expect(insertsOf('A new paragraph', after), 'premise: the re-tag skipped the posted insert').toEqual([]);

      ackReportsApi({ session: reportSession(), through: es, refused: true, refusedReports: [es] });
      await sleep(150);

      const again = insertsOf('A new paragraph', after);
      expect(
        again.map((i) => i.tempId),
        "the refused report's new paragraph was not sent again"
      ).toEqual([tempId]);
      expect(again[0].afterBlockId, 'the insert is not anchored on the paragraph it follows').toBe(
        zoomMode ? 'np4' : 'np2'
      );
    });

    it(`W6 (${where}) companion: an applied report's acknowledgement sends nothing again`, async () => {
      const { view } = await makeEditor([zoomNotesMarkerPlugin]);
      captureReports();
      if (zoomMode) await loadSection(breakSection, ['b1', 'p3', 'p4'], true);
      else await loadSection(chapter, ['h', 'p1', 'p2'], false);
      const { es, tempId, after } = await liveSaveAcrossAReturn(view, zoomMode);

      ackReportsApi({ session: reportSession(), through: es, idMapping: { [tempId]: 'row-new' } });
      await sleep(150);

      expect(
        insertsOf('A new paragraph', after),
        "an applied report's insert was sent again (a doubled paragraph)"
      ).toEqual([]);
      expect(idsInOrder(), 'the applied insert did not take its row id').toContain('row-new');
    });
  }

  for (const zoomMode of [true, false]) {
    for (const ackFirst of [true, false]) {
      const where = `${zoomMode ? 'zoomed' : 'unzoomed'}, the superseded acknowledgement ${ackFirst ? 'before' : 'after'} the push`;

      it(`W8 (${where}): the read posts a still-undetected Return's report and covers it; no second report of the insert`, async () => {
        const { view } = await makeEditor([zoomNotesMarkerPlugin]);
        captureReports();
        if (zoomMode) await loadSection(breakSection, ['b1', 'p3', 'p4'], true);
        else await loadSection(chapter, ['h', 'p1', 'p2'], false);
        // The Return and its typing, then the live save's read at once: the detection's debounce has not run yet.
        returnAndType(view, zoomMode ? 'P4 ends' : 'Second paragraph', 'A new paragraph');
        expect(insertsOf('A new paragraph', 0), 'premise: nothing posted before the read').toEqual([]);

        const read = getContentForWholeWrite();

        const posted = reports.filter((r) => r.changes.inserts.some((i) => i.textContent === 'A new paragraph'));
        expect(posted.length, "the read did not post the Return's report in its own call").toBe(1);
        expect(read.reportSession).toBe(reportSession());
        expect(read.reportThrough, "the read's number does not cover the Return's report").toBeGreaterThanOrEqual(
          posted[0].es
        );
        expect(read.markdown, 'premise: the read holds the new paragraph').toContain('A new paragraph');
        const after = reports.length;
        const newIds = zoomMode ? ['nb1', 'np3', 'np4', 'nnew'] : ['nh', 'np1', 'np2', 'nnew'];
        const metas = zoomMode
          ? [breakMeta, paraMeta, paraMeta, paraMeta]
          : [headingMeta, paraMeta, paraMeta, paraMeta];
        const push = () => syncBlockIds(newIds, zoomMode, metas, { wholeDocumentWrite: true, readToken: read.token });
        const supersededAck = () => ackReportsApi({ session: read.reportSession, through: read.reportThrough });

        if (ackFirst) {
          supersededAck();
          push();
        } else {
          push();
          supersededAck();
        }
        await sleep(150);

        expect(idsInOrder(), "the new block did not take the read's row id").toEqual(newIds);
        expect(insertsOf('A new paragraph', after), 'the covered insert went out again (a doubled paragraph)').toEqual(
          []
        );
      });
    }
  }

  for (const tailFirst of [false, true]) {
    const order = tailFirst ? 'before the push' : 'after the push';

    it(`W7: the tail call changes only the mini-Notes, in one transaction (${order})`, async () => {
      const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
      const { view, posted } = await makeEditor([zoomNotesMarkerPlugin]);
      setContentWithBlockIds(markdownOf(breakSection), ['b1', 'p3', 'p4'], { zoomMode: true });
      await waitForRAF();
      takePendingAsReport();
      const read = getContentForWholeWrite();
      typeInto(view, 'P4 ends', ' Typed after the read.');
      const caret = endOfParagraph(view, 'P4 ends');
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, caret)));
      const body = view.state.doc.cut(0, zoomNotesBoundary(view.state.doc));
      const newTail = '\n\n<!-- ::zoom-notes:: -->\n# Notes\n\n[^1]: The first note.\n\n[^2]: The second note.\n';
      // The tail call's own transactions. Milkdown's heading-id plugin follows any change that makes a heading (the mini-Notes "# Notes")
      // with its own transaction (meta `MILKDOWN_HEADING_ID$`, ids of headings only): that one is not the tail call's.
      let dispatches = 0;
      const dispatch = view.dispatch.bind(view);
      const tail = (): boolean => {
        view.dispatch = (tr) => {
          const metas = Object.keys((tr as unknown as { meta?: Record<string, unknown> }).meta ?? {});
          if (!metas.some((key) => key.startsWith('MILKDOWN_HEADING_ID'))) dispatches += 1;
          dispatch(tr);
        };
        const ok = replaceZoomNotesTail(newTail);
        view.dispatch = dispatch;
        return ok;
      };
      const push = () =>
        syncBlockIds(['nb1', 'np3', 'np4'], true, [breakMeta, paraMeta, paraMeta], {
          wholeDocumentWrite: true,
          readToken: read.token,
        });

      if (tailFirst) {
        expect(tail(), 'the tail call refused').toBe(true);
        push();
      } else {
        push();
        expect(tail(), 'the tail call refused').toBe(true);
      }

      expect(dispatches, 'the tail did not change in exactly one transaction').toBe(1);
      const boundary = zoomNotesBoundary(view.state.doc);
      expect(view.state.doc.cut(0, boundary).eq(body), 'the tail call changed the body').toBe(true);
      expect(view.state.selection.from, 'the tail call moved the caret').toBe(caret);
      const tailText = view.state.doc.textBetween(boundary, view.state.doc.content.size, '\n');
      expect(tailText, 'the new definition is not in the tail').toContain('The second note.');
      expect(idsInOrder(), 'the section takes the new ids; the mini-Notes stay without').toEqual(['nb1', 'np3', 'np4']);
      const report = takePendingAsReport();
      expect(
        report.updates.map((u) => [u.id, u.textContent]),
        'the typing since the read was not re-sent under its new id'
      ).toEqual([['np4', 'P4 ends with a third line Typed after the read.']]);
      expect(report.inserts, 'a mini-Notes block went out as a body row').toEqual([]);
      expect(report.deletes, 'the tail change was reported as a delete').toEqual([]);
      expect(parityLines(posted, warn), 'the flagged push fell back to keeping the old ids').toEqual([]);
    });
  }
});
