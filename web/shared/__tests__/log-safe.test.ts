// t-c151766b (finishing t-561c4083): the diagnostic log holds no pieces of the document.
// Part 1: the three helpers the editors' log lines use (shared/log-safe.ts).
// Part 2: a scan of the editors' own source (both bundles, every folder under their src, and shared/), the guard for the sites no
// runtime test drives: no log line, trace line or reply may forward an exception's text, an image file name or a footnote's label.
// The runtime tests that make real catch paths throw are in milkdown/src/__tests__/log-text-scrub*.test.ts and
// codemirror/src/__tests__/log-text-scrub.test.ts.
// biome-ignore-all lint/suspicious/noTemplateCurlyInString: the scan's samples are lines of source text, not templates

import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { describeError, describeFileName, describeLabel } from '../log-safe';

const MARKER = 'SECRET-DOC-TEXT-123';

/**
 * The table `describeError` and the native page script's copy of it (`EditorErrorCapture.describeErrorFunction`) are both tested
 * against: the Swift test `DiagnosticLogErrorTextPrivacyTests` reads the same file, so the two copies cannot drift apart.
 */
const DESCRIBE_ERROR_CASES: Array<{ input: string; expected: string }> = JSON.parse(
  readFileSync(join(fileURLToPath(new URL('.', import.meta.url)), 'describe-error-cases.json'), 'utf8')
);

describe('describeError', () => {
  it('gives the class name and the length of the message, never the message', () => {
    const message = `Invalid content for node paragraph: <paragraph("${MARKER}")>`;
    const described = describeError(new RangeError(message));
    expect(described).toBe(`RangeError(messageLen=${message.length})`);
    expect(described).not.toContain(MARKER);
  });

  it('does not trust an error name that is not a plain identifier', () => {
    const error = new Error('x');
    error.name = `Odd ${MARKER}`;
    expect(describeError(error)).toBe('Error(messageLen=1)');
  });

  it('describes a thrown string, an error-shaped object and other values without quoting them', () => {
    expect(describeError(MARKER)).toBe(`string(len=${MARKER.length})`);
    expect(describeError({ name: 'TypeError', message: MARKER })).toBe(`TypeError(messageLen=${MARKER.length})`);
    expect(describeError({ text: MARKER })).toBe('object');
    expect(describeError(null)).toBe('null');
    expect(describeError(undefined)).toBe('undefined');
    expect(describeError(42)).toBe('number');
  });

  it('gives what the shared table says for every input (the native script copy is tested against the same table)', () => {
    expect(DESCRIBE_ERROR_CASES.length).toBeGreaterThanOrEqual(10);
    for (const { input, expected } of DESCRIBE_ERROR_CASES) {
      const value = new Function(`return (${input});`)();
      expect(describeError(value), input).toBe(expected);
    }
  });
});

describe('describeFileName and describeLabel', () => {
  it('keeps the length and an image extension of a file name, never the name', () => {
    expect(describeFileName('my-thesis-figure.png')).toBe('len=20 ext=.png');
    expect(describeFileName('Holiday.JPEG')).toBe('len=12 ext=.jpeg');
    expect(describeFileName('scan.tiff')).toBe('len=9 ext=.tiff');
    expect(describeFileName('no extension at all')).toBe('len=19 ext=none');
  });

  it('logs no ending that is not an image extension: part of a name after its last dot can be a word of the document', () => {
    expect(describeFileName('J.Smith')).toBe('len=7 ext=none');
    expect(describeFileName('notes.draft')).toBe('len=11 ext=none');
    expect(describeFileName(`weird.${MARKER}`)).toBe(`len=${`weird.${MARKER}`.length} ext=none`);
    expect(describeFileName('trailing dot.')).toBe('len=13 ext=none');
    expect(describeFileName('photo.png.backup')).toBe('len=16 ext=none');
  });

  it('keeps a numeric footnote label and reduces a custom one to its length', () => {
    expect(describeLabel('7')).toBe('7');
    expect(describeLabel('12')).toBe('12');
    expect(describeLabel(`note-${MARKER}`)).toBe(`custom(len=${`note-${MARKER}`.length})`);
    expect(describeLabel('')).toBe('custom(len=0)');
  });
});

// === Part 2: the scan ===

const webRoot = join(fileURLToPath(new URL('.', import.meta.url)), '..', '..');

/** Every .ts source file under `folder` (every subfolder too), without the tests, type declarations and `except`. */
function sourceFiles(folder: string, except: string[] = []): string[] {
  const found: string[] = [];
  const walk = (dir: string): void => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) {
        if (entry.name !== '__tests__' && entry.name !== 'node_modules') walk(path);
      } else if (entry.name.endsWith('.ts') && !entry.name.endsWith('.d.ts') && !except.includes(entry.name)) {
        found.push(path);
      }
    }
  };
  walk(join(webRoot, folder));
  return found;
}

/** Code lines only (comment-only lines skipped), with their 1-based line numbers. */
function codeLines(source: string): Array<{ n: number; text: string }> {
  return source
    .split('\n')
    .map((text, index) => ({ n: index + 1, text }))
    .filter(({ text }) => !/^\s*(\/\/|\*|\/\*)/.test(text));
}

/** Where the scan allows a pattern, and why: nothing here reaches Swift's log. */
const ALLOWED: Array<{ file: RegExp; line: RegExp; why: string }> = [
  { file: /spellcheck-plugin\.ts$/, line: /result\.message/, why: "LanguageTool's own rule message, not the document" },
  { file: /math-edit-popup\.ts$/, line: /err\?\.message/, why: "KaTeX's message shown in the popup, not logged" },
  { file: /api-content\.ts$/, line: /console\.error/, why: 'console output is not bridged to the diagnostic log' },
  { file: /block-id-plugin\.ts$/, line: /new Error\(\)\.stack/, why: 'a stack of function names, no message' },
  {
    file: /spellcheck-(menu|popover)\.ts$/,
    line: /options\.(message|shortMessage)/,
    why: "LanguageTool's text shown in a popup, not logged",
  },
  {
    file: /api-content\.ts$/,
    line: /invariant violated: \$\{reason\}/,
    why: '`reason` is a fixed label of the merge invariant',
  },
  {
    file: /citation-edit-popup\.ts$/,
    line: /closing popup: \$\{reason\}/,
    why: "`reason` is the popup's own close-reason word",
  },
  {
    file: /derived-equivalence\.ts$/,
    line: /\$\{e\}/,
    why: '`e` is a child index of the document there (the file has no catch)',
  },
];

/** The names a caught value goes by, in any file: the usual ones, plus whatever a catch clause of the file names it. */
const USUAL_CAUGHT_NAMES = ['e', 'err', 'error', 'ex', 'reason'];

function caughtNames(source: string): string[] {
  const names = new Set(USUAL_CAUGHT_NAMES);
  for (const match of source.matchAll(/\bcatch\s*\(\s*([A-Za-z_$][\w$]*)|\.catch\(\s*\(?\s*([A-Za-z_$][\w$]*)/g)) {
    names.add(match[1] ?? match[2]);
  }
  return [...names];
}

const escapeForRegExp = (text: string): string => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** What no source line may hold, whatever the receiver. */
const BANNED: Array<{ name: string; pattern: RegExp }> = [
  { name: 'an error message', pattern: /\.message\b/ },
  { name: 'an error stack', pattern: /\.stack\b/ },
  // The reason of a rejected promise (`event.reason` of an unhandledrejection) is a thrown value; a plain `gate.reason` is a fixed word.
  {
    name: 'a rejection reason turned into text',
    pattern: /\$\{[^}]*\b(?:e|ev|evt|event)\.reason\b[^}]*\}|String\(\s*(?:e|ev|evt|event)\.reason\s*\)/,
  },
  { name: 'an image file name', pattern: /\$\{(?![^}]*describeFileName\()[^}]*\b(?:imageFile|file|f)\.name\b[^}]*\}/ },
  { name: 'a raw footnote label in a log line', pattern: /label=\$\{label\}/ },
];

/** What no source line may do with a caught value (named `v`): turn it into text. */
const BANNED_FOR_CAUGHT: Array<{ name: string; pattern: (v: string) => RegExp }> = [
  { name: 'a thrown value turned into a string', pattern: (v) => new RegExp(`\\bString\\(\\s*${v}\\s*\\)`) },
  { name: 'a thrown value interpolated', pattern: (v) => new RegExp(`\\$\\{\\s*${v}\\s*\\}`) },
  { name: 'a thrown value converted with toString()', pattern: (v) => new RegExp(`\\b${v}\\??\\.toString\\(\\)`) },
  {
    name: 'a thrown value concatenated to a string',
    pattern: (v) => new RegExp(`['"\`]\\s*\\+\\s*${v}\\b(?![\\w$.(\\[])|(?<![\\w$.])${v}\\s*\\+\\s*['"\`]`),
  },
  { name: 'a thrown value serialised as JSON', pattern: (v) => new RegExp(`JSON\\.stringify\\(\\s*${v}\\b`) },
];

/** The banned things one source line holds, by name (`names` are the caught-value names of its file). */
function bannedIn(text: string, names: string[]): string[] {
  const hits = BANNED.filter(({ pattern }) => pattern.test(text)).map(({ name }) => name);
  for (const { name, pattern } of BANNED_FOR_CAUGHT) {
    if (names.some((v) => pattern(escapeForRegExp(v)).test(text))) hits.push(name);
  }
  return hits;
}

describe('the scan itself (a pattern that matched nothing would pass for the wrong reason)', () => {
  const names = ['e', 'err', 'error', 'ex', 'reason', 'caught'];

  it('flags every way of turning a caught value into text', () => {
    const flagged = [
      'log(`failed: ${e}`)',
      'log(`failed: ${ err }`)',
      'log(`failed: ${error}`)',
      'log(`failed: ${reason}`)',
      'log(`failed: ${caught}`)',
      'log(String(ex))',
      'log(String(err))',
      'log(e.toString())',
      'log(error?.toString())',
      "log('failed: ' + e)",
      "log('' + err)",
      "log(error + ' failed')",
      'log(JSON.stringify(e))',
      'log(JSON.stringify(error, null, 2))',
      'log(e instanceof Error ? e.message : String(e))',
      'log(err.stack)',
      'log(`failed: ${event.reason}`)',
      'log(String(event.reason))',
      'log(`drop ${imageFile.name}`)',
      'log(`drop ${file.name} ${other}`)',
    ];
    for (const text of flagged) expect(bannedIn(text, names), text).not.toEqual([]);
  });

  it('flags nothing that goes through the helpers or does not name a caught value', () => {
    const fine = [
      'log(`failed: ${describeError(e)}`)',
      'log(`drop ${describeFileName(imageFile.name)}`)',
      'log(`label ${describeLabel(label)}`)',
      "log('step ' + index)",
      'log(`event ${name}`)',
      "log('failed: ' + describeError(e))",
      'const message = items.length',
      "const next = e.target + 'x'",
      'const total = e1 + 1',
    ];
    for (const text of fine) expect(bannedIn(text, names), text).toEqual([]);
  });
});

describe('the editors forward no exception text, file name or footnote label to the log (t-c151766b)', () => {
  const files = [
    ...sourceFiles('milkdown/src'),
    ...sourceFiles('codemirror/src'),
    ...sourceFiles('shared', ['log-safe.ts']),
  ];

  it('scans a believable number of files, subfolders included, and the shared folder', () => {
    expect(files.length).toBeGreaterThan(60);
    expect(files.some((file) => file.includes(`${join('shared', 'position-popup.ts')}`))).toBe(true);
    expect(files.some((file) => file.endsWith('log-safe.ts'))).toBe(false);
    expect(files.some((file) => file.includes('__tests__'))).toBe(false);
  });

  it('no source line turns a thrown value, an error message, a stack or an image file name into text', () => {
    const offenders: string[] = [];
    for (const file of files) {
      const source = readFileSync(file, 'utf8');
      const names = caughtNames(source);
      for (const { n, text } of codeLines(source)) {
        const hits = bannedIn(text, names);
        if (hits.length === 0) continue;
        if (ALLOWED.some((allowed) => allowed.file.test(file) && allowed.line.test(text))) continue;
        offenders.push(`${file.slice(webRoot.length + 1)}:${n}: ${hits.join(', ')}: ${text.trim()}`);
      }
    }
    expect(offenders).toEqual([]);
  });
});
