// macOS inline text prediction (t-717a0bc5), used by the Rich Text editor (Markdown never shows predictions).
//
// When the user pauses in the middle of a word, macOS shows the rest of a predicted word in gray after the caret. WebKit delivers
// that prediction as a `beforeinput` of type `insertReplacementText` that swaps the partial word before a collapsed caret for the
// whole predicted word ("realisti" -> "realistic"), followed by an empty `compositionend` in the same task. A word picked from
// the completion list has the same shape but no `compositionend`. The gray text is a suggestion, not text the user typed: it
// must stay out of the document until the user accepts it. (Design source: the ProseMirror-in-WKWebView fix in
// unwired-dev/product PR #2984.)

/** The parts of an `InputEvent` the replacement handlers read. A real `InputEvent` fits it; tests pass a small fake. */
export interface ReplacementInputLike {
  readonly inputType: string;
  readonly data: string | null;
  readonly dataTransfer: { getData(format: string): string } | null;
  getTargetRanges(): readonly TargetRangeLike[];
  preventDefault(): void;
}

/** The DOM ends of a `beforeinput` target range (a `StaticRange` fits it). */
export interface TargetRangeLike {
  readonly startContainer: Node;
  readonly startOffset: number;
  readonly endContainer: Node;
  readonly endOffset: number;
}

/**
 * True when a text replacement has the shape of a word completion: the caret is collapsed at the end of the replaced range, the
 * replaced text is one non-empty run with no whitespace (the partial word), and the replacement starts with it, exactly (case
 * matters, so "i" -> "I" and "teh" -> "the" are corrections, not completions) and is longer.
 */
export function isWordCompletionShape(
  replacedText: string,
  replacement: string,
  collapsedCaretAtEnd: boolean
): boolean {
  if (!collapsedCaretAtEnd) return false;
  if (replacedText.length === 0 || /\s/u.test(replacedText)) return false;
  return replacement.length > replacedText.length && replacement.startsWith(replacedText);
}
