// @vitest-environment jsdom
// t-80a57748, the first-mount route on its own: main.ts hands Milkdown an explicit one-empty-paragraph default value.
//
// The first mount parses the default value once, while the editor is being built. first-open-empty-doc.test.ts covers the real first
// mount, but there the parser wrapper in section-break-plugin.ts (which turns the parser's "no blocks, so the auto-filled section break"
// result into an empty paragraph) would rescue an empty-string default on its own, so that test cannot tell whether main.ts's own
// default does its job. Here the wrapper is taken out of the editor, so the empty paragraph on the first page can only come from the
// default value main.ts sets. (The wrapper itself is covered by the `(b)` tests of the other file.)

import { editorViewCtx, parserCtx } from '@milkdown/kit/core';
import type { EditorView } from '@milkdown/kit/prose/view';
import { afterEach, describe, expect, it, vi } from 'vitest';

// The first test of a file imports the whole editor (about four seconds cold), which can pass the 5 s default on a loaded machine.
vi.setConfig({ testTimeout: 30_000 });

vi.mock('../section-break-plugin', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../section-break-plugin')>();
  return {
    ...actual,
    sectionBreakPlugin: actual.sectionBreakPlugin.filter((plugin) => plugin !== actual.emptyParseParagraphPlugin),
  };
});

function topLevelTypes(view: EditorView): string[] {
  const names: string[] = [];
  view.state.doc.forEach((node) => {
    names.push(node.type.name);
  });
  return names;
}

describe('the first page of a new project without the parser wrapper (t-80a57748)', () => {
  afterEach(() => {
    delete (window as any).webkit;
    document.body.innerHTML = '';
    vi.resetModules();
  });

  it('is one empty paragraph and shows no section-break glyph: the default value main.ts sets does it', async () => {
    const root = document.createElement('div');
    root.id = 'editor';
    document.body.appendChild(root);
    (window as any).webkit = { messageHandlers: { paintComplete: { postMessage: vi.fn() } } };
    await import('../main');
    const { getEditorInstance } = await import('../editor-state');
    await vi.waitFor(() => expect(getEditorInstance()).not.toBeNull(), { timeout: 5000, interval: 25 });
    const editor = getEditorInstance()!;
    const view = editor.ctx.get(editorViewCtx);

    // The wrapper really is out: parsing empty markdown gives the auto-filled section break, so the paragraph below is not its doing.
    const parsed = editor.action((ctx) => ctx.get(parserCtx)(''));
    const parsedTypes: string[] = [];
    (parsed as any).forEach((node: any) => {
      parsedTypes.push(node.type.name);
    });
    expect(parsedTypes).toEqual(['section_break']);

    expect(topLevelTypes(view)).toEqual(['paragraph']);
    expect(view.state.doc.textContent).toBe('');
    expect(root.querySelector('.section-break')).toBeNull();
  });
});
