// Words for the diagnostic log that say WHAT happened without quoting the document (t-c151766b, finishing t-561c4083).
//
// The diagnostic file is what a user may attach to a bug report, so it must hold no pieces of the book. Three things the web
// editors used to log carried some: an exception's message (ProseMirror puts up to 50 characters of the node it choked on into
// the message of an error such as "Invalid content for node ..."), an image's file name, and a footnote's custom label. A line
// that needs to name one of them builds it with the helpers below, inside the log call:
//   - describeError(e)      -> "RangeError(messageLen=57)": the kind of error and how long its message was, never the message
//   - describeFileName(n)   -> "len=18 ext=.png": the length and an image extension ("ext=none" for any other), never the name
//   - describeLabel(l)      -> "3" for a numeric footnote label, "custom(len=9)" for a label the writer chose
// Shared by both editor bundles (Milkdown and CodeMirror); `web/shared/__tests__/log-safe.test.ts` and the per-site tests in the
// bundles' `__tests__` folders (`log-text-scrub*.test.ts`) pin the sites.

const PLAIN_NAME = /^[A-Za-z][A-Za-z0-9_]{0,39}$/;

/**
 * What a caught value was, without what it said. An error or anything shaped like one gives its class name (only when that is a
 * plain identifier) and the length of its message; a thrown string gives its length; anything else gives its `typeof`. The
 * message text itself is never included: it may quote document text.
 *
 * The native page script that forwards uncaught errors (`EditorErrorCapture.describeErrorFunction` in the Swift app) holds a copy of
 * this function; `__tests__/describe-error-cases.json` is the table both copies are tested against, so they cannot drift apart.
 */
export function describeError(e: unknown): string {
  if (e !== null && typeof e === 'object') {
    const shaped = e as { name?: unknown; message?: unknown };
    if (typeof shaped.message === 'string' || typeof shaped.name === 'string') {
      const name = typeof shaped.name === 'string' && PLAIN_NAME.test(shaped.name) ? shaped.name : 'Error';
      const messageLen = typeof shaped.message === 'string' ? shaped.message.length : 0;
      return `${name}(messageLen=${messageLen})`;
    }
    return 'object';
  }
  if (typeof e === 'string') return `string(len=${e.length})`;
  if (e === null) return 'null';
  return typeof e;
}

/** The extensions of the image files a writer drops or pastes into the editor. */
const IMAGE_EXTENSIONS = new Set([
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'svg',
  'heic',
  'heif',
  'tif',
  'tiff',
  'bmp',
  'avif',
]);

/**
 * An image's file name as the log may hold it: its length and the extension when it is an image extension (png, jpg, ... , lower-cased),
 * `ext=none` for any other ending, never the name. The extension is not taken from the name as written: a name such as `J.Smith` would
 * otherwise put its last word in the log.
 */
export function describeFileName(name: unknown): string {
  const text = typeof name === 'string' ? name : String(name ?? '');
  const dot = text.lastIndexOf('.');
  const extension = dot >= 0 ? text.slice(dot + 1).toLowerCase() : '';
  return IMAGE_EXTENSIONS.has(extension) ? `len=${text.length} ext=.${extension}` : `len=${text.length} ext=none`;
}

/** A footnote label as the log may hold it: a numeric label (the usual kind) as it is, any other label as its length. */
export function describeLabel(label: unknown): string {
  const text = typeof label === 'string' ? label : String(label ?? '');
  return /^[0-9]{1,6}$/.test(text) ? text : `custom(len=${text.length})`;
}
