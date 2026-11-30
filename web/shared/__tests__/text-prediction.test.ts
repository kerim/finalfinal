// isWordCompletionShape (t-717a0bc5): which macOS text replacements have the shape of a word completion (the partial word
// before a collapsed caret, swapped for a longer word that starts with it) and which are corrections.
import { describe, expect, it } from 'vitest';
import { isWordCompletionShape } from '../text-prediction';

describe('isWordCompletionShape', () => {
  it('is true for a partial word completed to a longer word ("realisti" -> "realistic") at a collapsed caret', () => {
    expect(isWordCompletionShape('realisti', 'realistic', true)).toBe(true);
  });

  it('is false for a spelling correction ("teh" -> "the"): the replacement does not start with the replaced text', () => {
    expect(isWordCompletionShape('teh', 'the', true)).toBe(false);
  });

  it('is false for a capitalisation ("i" -> "I"): case matters', () => {
    expect(isWordCompletionShape('i', 'I', true)).toBe(false);
  });

  it('is false when the caret is not collapsed at the end of the replaced range', () => {
    expect(isWordCompletionShape('realisti', 'realistic', false)).toBe(false);
  });

  it('is false when nothing is replaced', () => {
    expect(isWordCompletionShape('', 'realistic', true)).toBe(false);
  });

  it('is false when the replaced text contains a space', () => {
    expect(isWordCompletionShape('a realisti', 'a realistic', true)).toBe(false);
  });

  it('is false when the replacement is no longer than the replaced text', () => {
    expect(isWordCompletionShape('realistic', 'realistic', true)).toBe(false);
  });
});
