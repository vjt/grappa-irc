import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, resolve } from "node:path";
import { describe, expect, it } from "vitest";

// issue 2270, shape point 3 — "all five sites call that renderer, none call
// `toLocale*` directly — enforceable with a lint rule so the next one cannot
// regress."
//
// This is that rule. It lives in vitest rather than in biome because the repo
// already enforces its source-shape invariants here (`moduleRootGuard`,
// `biomePin`, `versionSource`), because biome's own rule set has nothing that
// expresses "this method, on this receiver, outside this module", and because a
// test can pin the PREDICATE with fixtures — a guard that has only ever run
// over a clean tree proves nothing about what it would catch.
//
// The invariant: a date's rendered notation is decided in ONE module. Five
// sites each calling `toLocaleString()` is how the same bug got written five
// times, and it is how a sixth would.

// The one door. It renders through `Intl.DateTimeFormat` with an explicitly
// resolved locale, never through an implicit `toLocale*` default.
const RENDERER = "src/lib/dateFormat.ts";

// Issue 362 — the same for everything else that `Intl` writes in a language.
// Numbers and lists come from `lib/i18n.ts`, durations and "ago" from the
// catalogue. `Segmenter` writes nothing, and `DisplayNames` gives a language its
// own name, so neither is here.
const TEXTS = "src/lib/i18n.ts";

const isTestFile = (rel: string): boolean =>
  rel.includes("__tests__") || /\.test\.tsx?$/.test(rel) || rel === "src/setupTests.ts";

// Prose carries the history: several comments quote the very calls this guard
// forbids, including `toLocaleUpperCase` in `radioLogoPlaceholder.ts` and
// `toLocaleDateString` in `buildCredits.ts`.
const isProse = (line: string): boolean => {
  const trimmed = line.trim();
  return trimmed.startsWith("//") || trimmed.startsWith("*") || trimmed.startsWith("/*");
};

// `toLocaleDateString` / `toLocaleTimeString` are date renderers whatever the
// receiver. `toLocaleString` is the ambiguous one — `Date` and `Number` both
// have it — and both are wrong: the default is the browser's language.
// `toLocaleUpperCase` / `toLocaleLowerCase` are NOT matched: they are a casing
// axis with its own documented posture (`radioLogoPlaceholder.ts`).
const LOCALE_CALL = /\.toLocale(?:Date|Time)?String\s*\(/;

const INTL_DATE = /\bIntl\.DateTimeFormat\b/;
const INTL_TEXT =
  /\bIntl\.(?:NumberFormat|ListFormat|PluralRules|RelativeTimeFormat|DurationFormat)\b/;

/** Every line number of one module's source that `pattern` finds. Pure over text. */
function lines(src: string, pattern: RegExp): number[] {
  const found: number[] = [];
  src.split("\n").forEach((line, i) => {
    if (isProse(line)) return;
    if (pattern.test(line)) found.push(i + 1);
  });
  return found;
}
const localeCallLines = (src: string): number[] => lines(src, LOCALE_CALL);

function sourceFiles(dir: string): string[] {
  const out: string[] = [];
  for (const entry of readdirSync(dir)) {
    const full = join(dir, entry);
    if (statSync(full).isDirectory()) out.push(...sourceFiles(full));
    else if (/\.tsx?$/.test(entry)) out.push(full);
  }
  return out;
}

describe("locale date guard (issue 2270 — the predicate)", () => {
  it("flags each of the three spellings", () => {
    expect(localeCallLines("  return new Date(x).toLocaleString();")).toEqual([1]);
    expect(localeCallLines("  return d.toLocaleDateString(undefined, opts);")).toEqual([1]);
    expect(localeCallLines("  return d.toLocaleTimeString();")).toEqual([1]);
  });

  it("ignores prose — the tree explains this bug in comments that quote it", () => {
    expect(localeCallLines("// never call .toLocaleString() from a render path")).toEqual([]);
    expect(localeCallLines(" * `toLocaleDateString` would make the roll say something")).toEqual(
      [],
    );
  });

  it("flags the objects of Intl that write in a language, and leaves the others", () => {
    expect(lines("const n = new Intl.NumberFormat(language);", INTL_TEXT)).toEqual([1]);
    expect(lines("const l = new Intl.ListFormat();", INTL_TEXT)).toEqual([1]);
    expect(lines("const d = new Intl.DateTimeFormat();", INTL_DATE)).toEqual([1]);
    expect(lines("const s = new Intl.Segmenter();", INTL_TEXT)).toEqual([]);
    expect(lines("const s = new Intl.DisplayNames([c], o);", INTL_TEXT)).toEqual([]);
  });

  it("leaves the casing axis alone — it is a different rule with its own posture", () => {
    expect(localeCallLines("  return s.toLocaleUpperCase();")).toEqual([]);
    expect(localeCallLines("  return s.toLocaleLowerCase();")).toEqual([]);
  });

  it("reports every offending line, not just the first", () => {
    expect(localeCallLines("a.toLocaleString();\nconst x = 1;\nb.toLocaleDateString();")).toEqual([
      1, 3,
    ]);
  });
});

describe("locale date guard (issue 2270 — one renderer, and it stays one)", () => {
  it("no module but the one of its kind formats in a language", () => {
    const found: string[] = [];
    for (const file of sourceFiles(resolve(process.cwd(), "src"))) {
      const rel = relative(process.cwd(), file);
      if (isTestFile(rel)) continue;
      const src = readFileSync(file, "utf8");
      const wrong = [
        ...localeCallLines(src),
        ...(rel === RENDERER ? [] : lines(src, INTL_DATE)),
        ...(rel === TEXTS ? [] : lines(src, INTL_TEXT)),
      ];
      found.push(...wrong.map((line) => `${rel}:${line}`));
    }

    expect(
      found,
      `dates go through lib/dateFormat.ts (issue 2270), numbers and lists through\n` +
        `lib/i18n.ts, durations through lib/duration.ts (issue 362):\n${found.join("\n")}`,
    ).toEqual([]);
  });

  it("still guards something — the renderer exists and resolves a locale itself", () => {
    // Without this, deleting `dateFormat.ts` (or gutting it back to a bare
    // `toLocale*`) would leave the sweep above vacuously green.
    const src = readFileSync(resolve(process.cwd(), RENDERER), "utf8");
    expect(src).toMatch(/Intl\.DateTimeFormat/);
    expect(src).toMatch(/export function resolveLocale/);
    expect(localeCallLines(src)).toEqual([]);
    const texts = readFileSync(resolve(process.cwd(), TEXTS), "utf8");
    expect(lines(texts, INTL_TEXT).length).toBeGreaterThan(0);
  });
});
