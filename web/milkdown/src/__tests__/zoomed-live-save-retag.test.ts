// @vitest-environment jsdom
//
// Feedback round 4b (break-zoom-notes, t-d75f855f; fb4-diag-V6RT.md, fb4b-verdict.md): typing lost when a zoomed Rich Text live save
// (the idle backup, Save Version, export) runs mid-typing. The save reads the zoomed page, rewrites the zoom range's rows (new ids, a
// new write epoch), then pushes the range's ids. A key typed after the read was reported under the old epoch, refused whole and still
// acknowledged; the zoomed push then reset the page's baseline over it, so it never reached the rows. Now the zoomed push carries the
// read token and runs the same re-tag as the whole-document write (R1): it aligns the new ids against the zoomed read, cut at the
// mini-Notes marker, and re-reports every edit made since the read.
//   W1  an edit after the read is reported under the new id (today: nothing);
//   W2  the same with a § inside the zoom, every row re-id'd: the re-tag, never PARITY MISMATCH (M2);
//   W3  an edit after the read whose report was already taken (refused and acknowledged in Swift) is sent again;
//   W4  a zoomed push without `wholeDocumentWrite` keeps the old route (M1).

import { afterEach, describe, expect, it, vi } from 'vitest';
import { getContentForWholeWrite, setContentWithBlockIds, syncBlockIds } from '../api-content';
import type { ExpectedBlockMeta } from '../types';
import { zoomNotesMarkerPlugin } from '../zoom-notes-marker-plugin';
// The harness tears the editor and the plugin state down after each test (its own afterEach).
import {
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

/** The mini-Notes tail a zoomed chapter with a footnote carries (no rows in the range, no ids). */
const miniNotes: Spec[] = [
  { name: 'zn', md: '<!-- ::zoom-notes:: -->' },
  { name: 'nh', md: '# Notes' },
  { name: 'nd', md: '[^1]: The first note.' },
];

/** A zoomed § section: its break, two paragraphs (the second footnoted), then its mini-Notes. */
const breakSection: Spec[] = [
  sectionBreak('b1'),
  para('p3', 'P3 follows the first break.'),
  para('p4', 'P4 ends with a third line[^1]'),
  ...miniNotes,
];

/** A zoomed chapter with a § inside it. */
const chapterWithBreak: Spec[] = [
  heading('h', 2, 'Impact on Language'),
  para('p1', 'P1 opens the chapter[^1]'),
  sectionBreak('b1'),
  para('p3', 'P3 follows the break'),
  ...miniNotes,
];

/** Loads `specs` as Swift's zoom does: ids for the section's own blocks, none for the mini-Notes. */
async function loadZoomed(specs: Spec[], ids: string[]): Promise<void> {
  setContentWithBlockIds(markdownOf(specs), ids, { zoomMode: true });
  await waitForRAF();
  takePendingAsReport();
  expect(idsInOrder(), 'premise: the zoom holds the section ids only').toEqual(ids);
}

/** The zoomed live save's read (Swift's `fetchContentForWholeWrite`). */
function zoomedRead(): number {
  const read = getContentForWholeWrite();
  expect(read.zoomed, 'premise: the read is marked zoomed').toBe(true);
  expect(read.token).toBeGreaterThan(0);
  return read.token;
}

function parityLines(posted: Posted, warn: ReturnType<typeof vi.spyOn>): string[] {
  const fromBridge = posted.map((p) => String(p.body?.message ?? '')).filter((m) => m.includes('PARITY MISMATCH'));
  const fromConsole = warn.mock.calls.map((call) => String(call[0])).filter((m) => m.includes('PARITY MISMATCH'));
  return [...fromBridge, ...fromConsole];
}

describe('feedback round 4b: the zoomed live save re-tags and re-sends the typing made since its read (t-d75f855f)', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('W1: a "." typed after the zoomed read is reported under the new id after the push', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    const { view, posted } = await makeEditor([zoomNotesMarkerPlugin]);
    await loadZoomed(breakSection, ['b1', 'p3', 'p4']);
    const token = zoomedRead();
    typeInto(view, 'P4 ends', '.');

    syncBlockIds(['nb1', 'np3', 'np4'], true, [breakMeta, paraMeta, paraMeta], {
      wholeDocumentWrite: true,
      readToken: token,
    });

    expect(idsInOrder(), 'the section takes the new ids; the mini-Notes stay without').toEqual(['nb1', 'np3', 'np4']);
    const report = takePendingAsReport();
    expect(
      report.updates.map((u) => [u.id, u.textContent]),
      'the typing made since the read was not sent again'
    ).toEqual([['np4', 'P4 ends with a third line.']]);
    expect(report.inserts, 'the mini-Notes or a section block went out as an insert').toEqual([]);
    expect(report.deletes).toEqual([]);
    expect(parityLines(posted, warn), 'the zoomed re-tag fell back to PARITY').toEqual([]);
  });

  it('W2: a § inside the zoom, every row re-id by the range write: the re-tag runs, never PARITY MISMATCH (M2)', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    const { view, posted } = await makeEditor([zoomNotesMarkerPlugin]);
    await loadZoomed(chapterWithBreak, ['h', 'p1', 'b1', 'p3']);
    const token = zoomedRead();
    typeInto(view, 'P3 follows', '.');

    syncBlockIds(['nh', 'np1', 'nb1', 'np3'], true, [headingMeta, paraMeta, breakMeta, paraMeta], {
      wholeDocumentWrite: true,
      readToken: token,
    });

    expect(parityLines(posted, warn), 'the § made the zoomed re-tag fall back to PARITY').toEqual([]);
    expect(idsInOrder()).toEqual(['nh', 'np1', 'nb1', 'np3']);
    const report = takePendingAsReport();
    expect(report.updates.map((u) => [u.id, u.textContent])).toEqual([['np3', 'P3 follows the break.']]);
    expect(report.inserts).toEqual([]);
    expect(report.deletes).toEqual([]);
  });

  it('W3: a "." whose report was already taken (refused and acknowledged in Swift) is sent again by the push', async () => {
    const { view } = await makeEditor([zoomNotesMarkerPlugin]);
    await loadZoomed(breakSection, ['b1', 'p3', 'p4']);
    const token = zoomedRead();
    typeInto(view, 'P4 ends', '.');
    await sleep(150); // the detection's debounce
    const refused = takePendingAsReport(); // the report Swift refused for its old epoch and acknowledged: the page forgets it
    expect(
      refused.updates.map((u) => u.id),
      'premise: the "." went out in a report under the old id'
    ).toEqual(['p4']);

    syncBlockIds(['nb1', 'np3', 'np4'], true, [breakMeta, paraMeta, paraMeta], {
      wholeDocumentWrite: true,
      readToken: token,
    });

    expect(
      takePendingAsReport().updates.map((u) => [u.id, u.textContent]),
      'the refused "." was not sent again'
    ).toEqual([['np4', 'P4 ends with a third line.']]);
  });

  it('W4: a zoomed push that does not follow a live save keeps the old route: ids set, nothing re-sent (M1)', async () => {
    const { view } = await makeEditor([zoomNotesMarkerPlugin]);
    await loadZoomed(breakSection, ['b1', 'p3', 'p4']);
    zoomedRead();
    typeInto(view, 'P4 ends', '.');

    syncBlockIds(['nb1', 'np3', 'np4'], true, [breakMeta, paraMeta, paraMeta]);

    expect(idsInOrder()).toEqual(['nb1', 'np3', 'np4']);
    expect(takePendingAsReport()).toEqual({ updates: [], inserts: [], deletes: [] });
  });
});
