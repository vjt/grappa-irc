import { readFileSync } from "node:fs";
import { compile } from "../../../scripts/po-core";
import type { Key, Text } from "../../lib/i18n";
import en from "../../locales/en";

// Issue 362 — for the tests that read the real `.po` files. A text that is not
// translated shows in English, and no test may be red for it.

const textsOf = (language: string): Record<string, Text> =>
  language === "en"
    ? en
    : compile(readFileSync(`src/locales/${language}.po`, "utf8"), language, en).texts;

/** What a page in `language` shows for `key`. */
export const shown = (language: string, key: Key): Text => textsOf(language)[key] ?? en[key];

/** Whether `language` has every text whose key matches: a test that quotes them is skipped if not. */
export function hasAll(language: string, keys: RegExp): boolean {
  const texts = textsOf(language);
  return Object.keys(en).every((key) => !keys.test(key) || texts[key] !== undefined);
}
