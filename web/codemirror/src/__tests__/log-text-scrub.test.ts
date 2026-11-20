// @vitest-environment jsdom
//
// t-c151766b (finishing t-561c4083): the diagnostic log must hold no pieces of the document, and a CodeMirror or ProseMirror exception
// message can quote some. Each test makes a real catch path of the Markdown editor throw an error whose message holds a recognisable
// marker and asserts the marker is in NOTHING that reaches Swift (a posted message or the returned reply), while the error KIND still
// arrives (which also proves the thrown error reached the catch block). `web/shared/__tests__/log-safe.test.ts` scans every source
// file for the forwarding patterns, for the sites no test drives (the structural Markdown commands' trace lines among them).

import { EditorState, type Extension } from '@codemirror/state';
import { EditorView } from '@codemirror/view';
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { applySwitchCarry, prepareIncomingSwitch, resetIncomingSwitchForTests } from '../api-switch';
import { planCarry } from '../api-transition';
import { setEditorView } from '../editor-state';
import { putBackRedo, resetSetAsideRedo, setAsideRedo } from '../redo-branch';
import { buildReplayDryRun, swapWithReplay } from '../typing-rebase';

const MARKER = 'SECRET-DOC-TEXT-123';
const boom = (): never => {
  throw new RangeError(`Position ${MARKER} is out of range for changeset`);
};

let post: ReturnType<typeof vi.fn>;
let extensionsOfTheRealPage: () => Extension[];

const everythingSentToSwift = (reply?: unknown): string =>
  JSON.stringify({ posted: post.mock.calls.map((call) => call[0]), reply: reply ?? null });

function expectNoMarkerButKind(sent: string): void {
  expect(sent).not.toContain(MARKER);
  expect(sent).toContain('RangeError');
}

beforeAll(async () => {
  post = vi.fn();
  (window as any).webkit = { messageHandlers: { errorHandler: { postMessage: post } } };
  const root = document.createElement('div');
  root.id = 'editor';
  document.body.appendChild(root);
  ({ buildExtensions: extensionsOfTheRealPage } = await import('../main'));
});

afterAll(() => {
  delete (window as any).webkit;
  document.body.innerHTML = '';
});

beforeEach(() => {
  post.mockClear();
  vi.spyOn(console, 'error').mockImplementation(() => {});
});

describe('the diagnostic log holds no exception text (t-c151766b), Markdown', () => {
  it('main.ts: the editor exception sink posts the kind of error, not its message or stack', () => {
    const state = EditorState.create({ extensions: extensionsOfTheRealPage() });
    const sinks = state.facet(EditorView.exceptionSink);
    expect(sinks.length).toBeGreaterThan(0);
    for (const sink of sinks) sink(new RangeError(`Position ${MARKER} is out of range for changeset`));
    expectNoMarkerButKind(everythingSentToSwift());
  });

  it('typing-rebase: buildReplayDryRun and swapWithReplay', () => {
    const planned = buildReplayDryRun({
      get targetState(): never {
        return boom();
      },
    } as any);
    expect(planned).toMatchObject({ ok: false });
    expectNoMarkerButKind(everythingSentToSwift(planned));

    const target = { doc: { eq: () => true }, selection: {} };
    const swapped = swapWithReplay(
      { state: {} } as any,
      { targetState: target, over: { target: {} }, steps: [] } as any,
      () => boom()
    );
    expect(swapped).toMatchObject({ ok: false });
    expectNoMarkerButKind(everythingSentToSwift(swapped));
  });

  it('api-transition: planCarry', () => {
    const changes = [
      {
        carriable: true,
        get changes(): never {
          return boom();
        },
      },
    ];
    const plan = planCarry('base', {} as any, changes as any, 'target', 'in', null);
    expect(plan).toMatchObject({ ok: false });
    expectNoMarkerButKind(everythingSentToSwift(plan));
  });

  it('api-switch: applySwitchCarry', () => {
    const view = new EditorView({ state: EditorState.create({ doc: 'carried text' }), parent: document.body });
    setEditorView(view);
    resetIncomingSwitchForTests();
    prepareIncomingSwitch();
    const reply = applySwitchCarry({
      from: 'carried text',
      get to(): string {
        return boom();
      },
    } as any);
    setEditorView(null);
    view.destroy();
    expect(reply).toMatchObject({ ok: false });
    expectNoMarkerButKind(everythingSentToSwift(reply));
  });

  it('redo-branch: putBackRedo', () => {
    resetSetAsideRedo();
    setAsideRedo('op-redo', { undone: [], doc: {} as any, depthAfterUndo: 0 }, ['op-redo']);
    const reply = putBackRedo(
      {
        get state(): never {
          return boom();
        },
      } as any,
      'op-redo',
      0,
      []
    );
    expect(reply).toMatchObject({ carried: false });
    expectNoMarkerButKind(everythingSentToSwift(reply));
  });
});

describe('the diagnostic log holds no footnote label (t-c151766b), Markdown', () => {
  it('scrollToFootnoteDefinition logs a custom label as its length and a numeric label as it is', async () => {
    const { scrollToFootnoteDefinition } = await import('../api');
    setEditorView(null);
    scrollToFootnoteDefinition(`custom-${MARKER}`);
    scrollToFootnoteDefinition('12');
    const sent = everythingSentToSwift();
    expect(sent).not.toContain(MARKER);
    expect(sent).toContain(`label=custom(len=${`custom-${MARKER}`.length})`);
    expect(sent).toContain('label=12 ');
  });
});
