// @vitest-environment jsdom
//
// t-c151766b (finishing t-561c4083): the diagnostic log must hold no pieces of the document. ProseMirror puts up to 50 characters of the
// node it choked on into an exception's message, so a catch block that forwards `error.message` to Swift's log (the errorHandler
// bridge, or the `reason` Swift logs from a reply) can carry document text. Each test below makes a real catch path of the editor
// throw an error whose message holds a recognisable marker and asserts the marker is in NOTHING that reaches Swift: not in a posted
// message, not in the reply the call returns. It also asserts the error KIND still arrives (the developer's information), which is
// what proves the thrown error reached the catch block at all.
//
// The last test pins a footnote's custom label. `log-text-scrub-serializer.test.ts` drives the block-sync serializer fallback on a real editor;
// `web/shared/__tests__/log-safe.test.ts` scans every source file for the forwarding patterns (and the image file name), for the sites no test drives.

import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import * as blockSync from '../block-sync-plugin';
import { setEditorInstance } from '../editor-state';
import * as footnotePlugin from '../footnote-plugin';
import { setTraceTyping } from '../typing-trace';
import { setQuickUndoPausedOpId, setTransitionToken } from '../undo-coordinator';

const MARKER = 'SECRET-DOC-TEXT-123';

let post: ReturnType<typeof vi.fn>;

/** Everything that reached Swift: every message posted on the errorHandler bridge, plus the value the call under test returned. */
const everythingSentToSwift = (reply?: unknown): string =>
  JSON.stringify({ posted: post.mock.calls.map((call) => call[0]), reply: reply ?? null });

function expectNoMarkerButKind(sent: string, kind: string): void {
  expect(sent).not.toContain(MARKER);
  expect(sent).toContain(kind);
}

/** A stand-in editor whose view is never read: the code under test throws first. */
const fakeView = { state: { doc: { content: { size: 0 } }, tr: { setMeta: () => ({}) } }, dispatch: () => {} };
const fakeEditor = { ctx: { get: () => fakeView } } as any;

beforeEach(() => {
  post = vi.fn();
  (window as any).webkit = { messageHandlers: { errorHandler: { postMessage: post } } };
  vi.spyOn(console, 'error').mockImplementation(() => {});
  vi.spyOn(console, 'log').mockImplementation(() => {});
});

afterEach(() => {
  vi.restoreAllMocks();
  setTransitionToken(null);
  setQuickUndoPausedOpId(null);
  setEditorInstance(null);
  setTraceTyping(false);
  delete (window as any).webkit;
});

/** `flushPendingBlockChanges` is step (a) inside the try block of every structural call below. */
function makeFlushThrow(): void {
  vi.spyOn(blockSync, 'flushPendingBlockChanges').mockImplementation(() => {
    throw new RangeError(`Invalid content for node paragraph: <paragraph("${MARKER}")>`);
  });
}

describe('the diagnostic log holds no exception text (t-c151766b), Rich Text', () => {
  it('syncLog describes an Error by its kind and the length of its message', async () => {
    const { syncLog } = await import('../sync-debug');
    syncLog('Test', new RangeError(`Position ${MARKER} out of range`));
    expectNoMarkerButKind(everythingSentToSwift(), 'RangeError');
  });

  it('api-transition: beginTransition and takeTransitionBatch', async () => {
    const transition = await import('../api-transition');
    makeFlushThrow();
    setEditorInstance(fakeEditor);
    const begin = transition.beginTransition();
    expectNoMarkerButKind(everythingSentToSwift(begin), 'RangeError');
    expect(begin).toMatchObject({ ok: false });

    setTransitionToken(7);
    const take = transition.takeTransitionBatch(7, () => ({ line: 1, column: 0 }));
    expectNoMarkerButKind(everythingSentToSwift(take), 'RangeError');
    expect(take).toMatchObject({ ok: false });
  });

  it('api-structural-swap: structuralSwapEditorFirst', async () => {
    const swap = await import('../api-structural-swap');
    makeFlushThrow();
    setEditorInstance(fakeEditor);
    const reply = swap.structuralSwapEditorFirst('0123456789abcdef', 'undo', {} as any);
    expectNoMarkerButKind(everythingSentToSwift(reply), 'RangeError');
    expect(reply).toMatchObject({ ok: false });
  });

  it('api-section-undo: undoSectionDeleteEditorFirst', async () => {
    const sectionUndo = await import('../api-section-undo');
    makeFlushThrow();
    setEditorInstance(fakeEditor);
    const reply = sectionUndo.undoSectionDeleteEditorFirst('0123456789abcdef');
    expectNoMarkerButKind(everythingSentToSwift(reply), 'RangeError');
    expect(reply).toMatchObject({ ok: false });
  });

  it('api-section-undo: resumeSyncAfterQuickUndo', async () => {
    const sectionUndo = await import('../api-section-undo');
    setQuickUndoPausedOpId('0123456789abcdef');
    setEditorInstance(fakeEditor);
    vi.spyOn(blockSync, 'setSyncPaused').mockImplementation(() => {
      throw new RangeError(`Invalid content for node paragraph: <paragraph("${MARKER}")>`);
    });
    const reply = sectionUndo.resumeSyncAfterQuickUndo();
    expectNoMarkerButKind(everythingSentToSwift(reply), 'RangeError');
    expect(reply).toMatchObject({ ok: false, resumed: true });
  });

  it('api-section-undo: putBackAfterQuickRedo writes only the kind in its trace line', async () => {
    const sectionUndo = await import('../api-section-undo');
    setEditorInstance({
      ctx: {
        get: () => {
          throw new RangeError(`Invalid content for node paragraph: <paragraph("${MARKER}")>`);
        },
      },
    } as any);
    sectionUndo.putBackAfterQuickRedo('0123456789abcdef', 'duplicate-editor-first');
    expectNoMarkerButKind(everythingSentToSwift(), 'RangeError');
  });

  it('editor-first-op: runEditorFirstChange', async () => {
    const editorFirst = await import('../editor-first-op');
    makeFlushThrow();
    setEditorInstance(fakeEditor);
    const reply = editorFirst.runEditorFirstChange('0123456789abcdef', 'delete', undefined, () => {
      throw new Error('not reached');
    });
    expectNoMarkerButKind(everythingSentToSwift(reply), 'RangeError');
    expect(reply).toMatchObject({ ok: false });
  });

  it('redo-branch: putBackSetAsideRedo', async () => {
    const redoBranch = await import('../redo-branch');
    const brokenDoc = {
      eq: () => {
        throw new RangeError(`Invalid content for node paragraph: <paragraph("${MARKER}")>`);
      },
    };
    redoBranch.setAsideRedoBranch(
      'op-redo',
      {
        branch: { eventCount: 1 },
        doc: brokenDoc,
        ids: new Map(),
        depthAfterUndo: 0,
      } as any,
      ['op-redo']
    );
    const reply = redoBranch.putBackSetAsideRedo({ state: { doc: {}, config: {} } } as any, 'op-redo', new Map());
    expectNoMarkerButKind(everythingSentToSwift(reply), 'RangeError');
    expect(reply).toMatchObject({ putBack: false });
  });

  it('typing-rebase: buildReplayDryRun', async () => {
    const typingRebase = await import('../typing-rebase');
    const targetState = {
      get doc(): never {
        throw new RangeError(`Invalid content for node paragraph: <paragraph("${MARKER}")>`);
      },
    };
    const reply = typingRebase.buildReplayDryRun(targetState as any, { steps: [{}] } as any);
    expectNoMarkerButKind(everythingSentToSwift(reply), 'RangeError');
    expect(reply).toMatchObject({ ok: false });
  });
});

describe('the diagnostic log holds no footnote label (t-c151766b), Rich Text', () => {
  it('scrollToFootnoteDefinition logs a custom label as its length and a numeric label as it is', () => {
    setEditorInstance(null);
    footnotePlugin.scrollToFootnoteDefinition(`custom-${MARKER}`);
    footnotePlugin.scrollToFootnoteDefinition('12');
    const sent = everythingSentToSwift();
    expect(sent).not.toContain(MARKER);
    expect(sent).toContain(`label=custom(len=${`custom-${MARKER}`.length})`);
    expect(sent).toContain('label=12 ');
  });
});
