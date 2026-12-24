import type { JSX } from "solid-js";
import en from "../locales/en";
import { BOOT_FETCH_TIMEOUT_MS } from "./bootTimeout";
import { browserLanguage, inTime, leaveLanguage } from "./languages";

// Issue 362 — the texts of the client in the language of the page.
//
// English is the source (`src/locales/en/`): its keys and the holes in its
// texts are the types of `t` and `rich`. The other languages are `.po` files,
// which `scripts/po-plugin.ts` compiles; each one is a chunk of its own.

/** A text, or one text for each plural form, chosen by the hole `{n}`. */
export type Text =
  | string
  | ({ readonly [form in Intl.LDMLPluralRule]?: string } & { readonly other: string });
type Texts = Readonly<Record<string, Text>>;

type Catalogue = typeof en;
export type Key = keyof Catalogue;
type Holes<S> = S extends `${string}{${infer Hole}}${infer Rest}` ? Hole | Holes<Rest> : never;
type HolesOf<K extends Key> = Catalogue[K] extends string
  ? Holes<Catalogue[K]>
  : Holes<Catalogue[K][keyof Catalogue[K]]>;
type Args<K extends Key, V> = [HolesOf<K>] extends [never]
  ? []
  : [{ readonly [H in HolesOf<K>]: H extends "n" ? number | `${number}` : V }];

const files = import.meta.glob<Texts>("../locales/*.po", { import: "default" });
const fileOf = (code: string) => files[`../locales/${code}.po`];

const STORAGE_KEY = "cicchetto.language";

// Reading the storage throws when the browser blocks it. This module runs
// before everything else, so an exception here would be a white page.
/** The choice of the person, as this browser has it: a language, or "auto". */
export function storedLanguage(): string {
  try {
    return localStorage.getItem(STORAGE_KEY) ?? "auto";
  } catch (_) {
    return "auto";
  }
}

/** Keeps the choice for the next start. A browser that refuses it starts as before. */
export function storeLanguage(language: string): void {
  try {
    localStorage.setItem(STORAGE_KEY, language);
  } catch (error) {
    console.warn("[i18n] the browser did not keep the language:", error);
  }
}

/** The stored language if we have it, or else the first of the browser's that is complete. */
function wantedLanguage(): string {
  const stored = storedLanguage();
  if (stored === "en" || fileOf(stored) !== undefined) return stored;
  return browserLanguage();
}

// Awaited here, at the top: a module that imports `t` runs after its language
// is loaded, so a constant can hold a text. English is in the main chunk and
// waits for nothing. The language of a page never changes: another language is
// another start of the page.
const wantedAtStart = wantedLanguage();
void leaveLanguage(wantedAtStart);
let language = wantedAtStart;
let translated: Texts = {};
try {
  const load = fileOf(language);
  if (load !== undefined) translated = await inTime(load(), BOOT_FETCH_TIMEOUT_MS);
} catch (error) {
  console.warn(`[i18n] the "${language}" texts did not load, the page is in English:`, error);
  language = "en";
}
document.documentElement.lang = language;

/**
 * Whether a new start would ask for another language than this one did. It reads
 * the storage back, so a browser that keeps nothing never gets a reload; and it
 * does not look at the language on the screen, which is English when the texts
 * did not load: that page would reload, or ask to, at every start.
 */
export const languageChanged = (): boolean => wantedLanguage() !== wantedAtStart;

/** The language that the page is in: what `<html lang>` says. */
export const pageLanguage = language;

const english: Texts = en;
const plural = new Intl.PluralRules(language);
const englishPlural = new Intl.PluralRules("en");
const grouped = new Intl.NumberFormat(language);
const plain = new Intl.NumberFormat(language, { useGrouping: false });
const tenths = new Intl.NumberFormat(language, {
  minimumFractionDigits: 1,
  maximumFractionDigits: 1,
});
// Our English has no comma before the "and", which is the British rule.
const list = new Intl.ListFormat(language === "en" ? "en-GB" : language);

/** A count, with the separators of the language: "12,345". */
export const formatNumber = (n: number): string => grouped.format(n);

/** A number without separators, for sizes: "1023", "2.7". */
export const formatPlain = (n: number): string => plain.format(n);

/** A number with one decimal, also when it is a zero: "2.0". */
export const formatTenths = (n: number): string => tenths.format(n);

/** Things in a row: "a, b and c". */
export const formatList = (items: readonly string[]): string => list.format(items);

function pieces(key: Key, args: Readonly<Record<string, unknown>> | undefined): unknown[] {
  const own = translated[key];
  const text = own ?? english[key] ?? key;
  // A text without a translation shows in English, and English chooses its form.
  const rule = own === undefined ? englishPlural : plural;
  const chosen =
    typeof text === "string" ? text : (text[rule.select(Number(args?.n))] ?? text.other);
  return chosen.split(/\{(\w+)\}/).map((piece, i) => {
    if (i % 2 === 0) return piece;
    const value = args?.[piece];
    return typeof value === "number" ? formatNumber(value) : value;
  });
}

/**
 * The text of `key`, with its holes filled. A number is written as the language
 * writes it, separators included; digits given as a text stay as they are.
 */
export const t = <K extends Key>(key: K, ...[args]: Args<K, string | number>): string =>
  pieces(key, args).join("");

/** The same with components in the holes: the translator can move them in the sentence. */
export const rich = <K extends Key>(key: K, ...[args]: Args<K, JSX.Element>): JSX.Element =>
  pieces(key, args) as JSX.Element;
