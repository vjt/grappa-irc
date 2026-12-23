import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  type Biome,
  CONTROLS,
  EXCLUSIONS,
  hasJsxText,
  PIN,
  rawTexts,
  runSelfTest,
  staleExceptions,
  verdict,
} from "../../scripts/raw-texts-core";

// Issue 362 — the ratchet on English texts written in the code. Two-sided like
// `restReads.test.ts`: what must be counted is shown counted, what must not is
// shown not counted, and the verdict is red in both directions.

describe("raw texts — what counts as a text for a person", () => {
  it.each(CONTROLS.map(([name, source, expected]) => ({ name, source, expected })))(
    "$name",
    ({ source, expected }) => {
      expect(rawTexts(source, "control.tsx")).toEqual(expected);
    },
  );

  it("the self-test the CLI runs before any verdict passes", () => {
    expect(runSelfTest()).toEqual([]);
  });

  it("a source that does not parse is a failure, not a file with no texts", () => {
    expect(() => rawTexts('const a = "Not found;', "bad.ts")).toThrow();
  });
});

describe("raw texts — the verdict", () => {
  const PINNED = { "src/A.tsx": 2 };
  const EXCLUDED = { "src/Login.tsx": { count: 1 } };
  const of = (a: number, login: number) =>
    verdict(new Map(Object.entries({ "src/A.tsx": a, "src/Login.tsx": login })), PINNED, EXCLUDED);

  it("is green on the exact match", () => {
    expect(of(2, 1)).toEqual({ ok: true, lines: [], total: 2 });
  });

  it("is red on a new text, also in a file that is done", () => {
    expect(of(3, 1).lines).toEqual([
      "src/A.tsx: 3 raw text(s), pinned at 2 — move the new one(s) to src/locales/en/",
    ]);
    expect(of(2, 2).lines).toEqual([
      "src/Login.tsx: 1 raw text(s), pinned at 0 — move the new one(s) to src/locales/en/",
    ]);
  });

  it("is red when a text went and the pin did not come down", () => {
    expect(of(1, 1).lines).toEqual(["src/A.tsx: 1 raw text(s), pinned at 2 — lower the pin to 1"]);
  });
});

describe("raw texts — the list of exceptions in biome.json", () => {
  const biome = (...includes: string[]): Biome => ({
    linter: { rules: { style: { noJsxLiterals: { options: { allowedStrings: ["×"] } } } } },
    overrides: [{ includes }],
  });
  const sources: Record<string, string> = {
    "src/Text.tsx": "<p>Not found</p>;",
    "src/Sign.tsx": "<button>\n  ×\n</button>;",
    "src/Done.tsx": '<p>{t("a.b")}</p>;',
  };

  it("names a file with no text left, and one that is gone", () => {
    const listed = biome("src/Text.tsx", "src/Sign.tsx", "src/Done.tsx", "src/Gone.tsx");
    expect(staleExceptions(listed, (file) => sources[file])).toEqual([
      "src/Sign.tsx",
      "src/Done.tsx",
      "src/Gone.tsx",
    ]);
  });

  it("reads the real list: the last override, with the files that still have texts", () => {
    const real: Biome = JSON.parse(readFileSync("biome.json", "utf8"));
    const listed = real.overrides.at(-1)?.includes ?? [];
    expect(listed).toContain("src/AdminNetworksTab.tsx");
    expect(listed).not.toContain("src/Login.tsx");
    expect(hasJsxText(readFileSync("src/Login.tsx", "utf8"), "src/Login.tsx", new Set())).toBe(
      true, // the two names in the logo
    );
  });
});

describe("raw texts — the pin", () => {
  it("has no entry for the screens that are done, and a reason for every exclusion", () => {
    for (const file of [
      "src/Login.tsx",
      "src/InstallSplash.tsx",
      "src/lib/connectingMessages.ts",
      "src/HomePane.tsx",
      "src/Sidebar.tsx",
      "src/BottomBar.tsx",
      "src/RailActions.tsx",
      "src/ComposeBox.tsx",
      "src/ScrollbackPane.tsx",
      "src/TopicBar.tsx",
      "src/MentionsWindow.tsx",
      "src/MembersPane.tsx",
      "src/lib/slashCommands.ts",
      "src/lib/compose.ts",
      "src/lib/commands/window.ts",
    ]) {
      expect(PIN).not.toHaveProperty([file]);
    }
    for (const [file, { count, why }] of Object.entries(EXCLUSIONS)) {
      expect(count, file).toBeGreaterThan(0);
      expect(why.length, file).toBeGreaterThan(20);
    }
  });
});
