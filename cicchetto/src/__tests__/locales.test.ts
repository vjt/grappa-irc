import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { compile, formsOf } from "../../scripts/po-core";
import { COMPLETE } from "../lib/languages";
import en from "../locales/en";

// Issue 362 — the real `.po` files of the languages in the menu. Never red for a
// text that is missing, fuzzy or made from an older English: that one shows in
// English, and `bun run missing:locales` lists it.
describe.each(COMPLETE.slice(1))("src/locales/%s.po", (language) => {
  const file = readFileSync(`src/locales/${language}.po`, "utf8");

  it("is a file that the build accepts", () => {
    expect(() => compile(file, language, en)).not.toThrow();
  });

  it("names itself, and as many plural forms as the client uses", () => {
    expect(file).toContain(`"Language: ${language}\\n"`);
    expect(file).toContain(`"Plural-Forms: nplurals=${formsOf(language).length};`);
  });
});

it("there are six languages at most, English included", () => {
  expect(COMPLETE[0]).toBe("en");
  expect(COMPLETE.length).toBeLessThanOrEqual(6);
});
