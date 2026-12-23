// What the ratchets of `bun run check` share: which files they read, and the
// comparison of what they count with the number pinned for each file. A count
// may only go down, and it goes down by lowering its pin in the same commit.
// What is counted, and why, is in `rest-reads-core.ts` (issue 2694) and
// `raw-texts-core.ts` (issue 362).

import { type Dirent, readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

/** How many each file has. A file absent here is pinned at 0. */
export type Pin = Readonly<Record<string, number>>;
/** How many in a file are not what the ratchet is about. */
export type Exclusions = Readonly<Record<string, { readonly count: number }>>;

/**
 * A production source file the gate reads: under `src/`, not a test, not the
 * vitest setup, not the vendored vodozemac build (which biome skips too).
 */
export function isProductionSource(path: string): boolean {
  return (
    path.startsWith("src/") &&
    /\.tsx?$/.test(path) &&
    !path.startsWith("src/__tests__/") &&
    !/\.(test|spec)\.tsx?$/.test(path) &&
    path !== "src/setupTests.ts" &&
    !path.startsWith("src/lib/e2e/vodozemac/")
  );
}

/** Every production source under `<root>/src`, as `src/…` paths, sorted. */
export function productionSources(root: string): string[] {
  const walk = (dir: string, prefix: string): string[] => {
    const out: string[] = [];
    let entries: Dirent[];
    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      return out;
    }
    for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
      const rel = `${prefix}/${entry.name}`;
      if (entry.isDirectory()) out.push(...walk(join(dir, entry.name), rel));
      else out.push(rel);
    }
    return out;
  };
  return walk(join(root, "src"), "src").filter(isProductionSource);
}

/**
 * What `count` finds in each file; a file with none is absent. Throws, naming
 * the file, when `count` cannot read one.
 */
export function countIn(
  root: string,
  files: readonly string[],
  count: (source: string, file: string) => number,
): Map<string, number> {
  const counts = new Map<string, number>();
  for (const file of files) {
    let n: number;
    try {
      n = count(readFileSync(join(root, file), "utf8"), file);
    } catch (e) {
      throw new Error(`${file}: ${e instanceof Error ? e.message : String(e)}`);
    }
    if (n > 0) counts.set(file, n);
  }
  return counts;
}

export type Verdict = {
  readonly ok: boolean;
  readonly lines: readonly string[];
  readonly total: number;
};

/** Compare each file's count with the pin and the exclusions. Exact both ways. */
export function compare(
  counts: ReadonlyMap<string, number>,
  pin: Pin,
  exclusions: Exclusions,
  { unit, cure }: { readonly unit: string; readonly cure: string },
): Verdict {
  const lines: string[] = [];
  let total = 0;
  const files = new Set([...counts.keys(), ...Object.keys(pin), ...Object.keys(exclusions)]);
  for (const file of [...files].sort()) {
    const found = counts.get(file) ?? 0;
    const excluded = exclusions[file]?.count ?? 0;
    if (excluded > 0 && found < excluded) {
      lines.push(
        `${file}: the exclusion names ${excluded} ${unit} and ${found} remain — shrink it`,
      );
      continue;
    }
    const counted = found - excluded;
    const pinned = pin[file] ?? 0;
    total += counted;
    if (counted > pinned) {
      lines.push(
        `${file}: ${counted} ${unit}, pinned at ${pinned} — ${cure}`,
      );
    } else if (counted < pinned) {
      lines.push(
        `${file}: ${counted} ${unit}, pinned at ${pinned} — lower the pin to ${counted}`,
      );
    }
  }
  return { ok: lines.length === 0, lines, total };
}
