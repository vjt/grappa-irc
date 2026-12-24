import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { compile } from "../../scripts/po-core";
import { SAS_EMOJI } from "../lib/e2e/sasEmoji";
import { COMPLETE } from "../lib/languages";
import en from "../locales/en";

// Issue 362 — two people compare the emoji, each in the language of their page.
// Two names that are the same would make two different emoji sound alike when
// they are read aloud. A name that is not translated shows in English.
describe("the names of the comparison emoji", () => {
  const keys = SAS_EMOJI.map(([, , key]) => key);

  it("are the specification's in English", () => {
    expect(keys.map((key) => en[key])).toEqual(SAS_EMOJI.map(([, name]) => name));
    expect(new Set(keys).size).toBe(64);
  });

  it.each(COMPLETE.slice(1))("are 64 in %s, none blank, none twice", (language) => {
    const { texts } = compile(readFileSync(`src/locales/${language}.po`, "utf8"), language, en);
    const names = keys.map((key) => texts[key] ?? en[key]);
    expect(names.filter((name) => typeof name !== "string" || name.trim() === "")).toEqual([]);
    expect(new Set(names.map((name) => String(name).toLowerCase())).size).toBe(64);
  });
});
