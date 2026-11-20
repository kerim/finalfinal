// @vitest-environment jsdom
//
// t-c151766b: block-sync's serializer fallback. When the stock serializer throws while a block's text is made, the block is written by the
// hand converter and a line is logged. The line used to carry the exception itself (message and stack); ProseMirror puts up to 50
// characters of the node into such a message. It now carries the kind of error and the length of its message only.

import { afterEach, describe, expect, it, vi } from 'vitest';
import { blockMarkdownFragment } from '../block-sync-plugin';
import * as cleanup from '../serialized-markdown-cleanup';
import { load, makeEditor, para } from './editor-first-harness';

const MARKER = 'SECRET-DOC-TEXT-123';

afterEach(() => {
  vi.restoreAllMocks();
});

describe('block-sync-plugin: the serializer fallback logs no exception text (t-c151766b)', () => {
  it('writes the block with the hand converter and posts only the error kind', async () => {
    const { view, posted } = await makeEditor();
    await load([para('p1', 'plain text of the block')]);
    posted.length = 0;
    vi.spyOn(cleanup, 'cleanupSerializedMarkdown').mockImplementation(() => {
      throw new RangeError(`Invalid content for node paragraph: <paragraph("${MARKER}")>`);
    });
    const fragment = blockMarkdownFragment(view.state.doc.firstChild!);
    expect(fragment).toContain('plain text of the block'); // the hand converter still produced the block
    const sent = JSON.stringify(posted);
    expect(sent).toContain('BlockSync:serializerFallback');
    expect(sent).toContain('RangeError');
    expect(sent).not.toContain(MARKER);
  });
});
