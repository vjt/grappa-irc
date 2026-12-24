// Issue 362 — the `.po` files of the translations: how they are read, what the
// build accepts, and how they are brought up to date with the English. Build
// code only: the browser gets the compiled object, never this.
import type { Text } from "../src/lib/i18n";

/** The English texts by key: the source of the keys and of the holes. */
export type English = Readonly<Record<string, Text>>;

/** One text of a `.po` file. `english` and `forms` have one element, or one for each plural form. */
export type Entry = {
  readonly key: string;
  readonly english: readonly string[];
  readonly forms: readonly string[];
  readonly fuzzy: boolean;
  /** The translator's own comments, and the English from before the last change. */
  readonly kept: readonly string[];
};

/**
 * The plural forms of a language that whole numbers use, in the order of
 * gettext: Italian "one, other", Polish "one, few, many". Large numbers can use
 * one more (Italian has "many" from a million): those show the last form.
 */
export function formsOf(language: string): Intl.LDMLPluralRule[] {
  const rules = new Intl.PluralRules(language);
  const used = new Set(Array.from({ length: 200 }, (_, n) => rules.select(n)));
  return (["zero", "one", "two", "few", "many", "other"] as const).filter((form) => used.has(form));
}

// In a text, `"` is written `\"`: a bare one is a mistake.
const FIELD =
  /^(?:(msgctxt|msgid|msgid_plural|msgstr|msgstr\[\d\]) )?("(?:[^"\\]|\\["\\nt])*")\s*$/;

/** The entries of a `.po` file, without the header. Throws on a line or an entry that it cannot read. */
export function readPo(file: string): Entry[] {
  return file.split(/\n\s*\n/).flatMap((block) => {
    const lines = block.split("\n").filter((line) => line.trim() !== "");
    const fields = new Map<string, string>();
    let field = "";
    for (const line of lines.filter((l) => !l.startsWith("#"))) {
      const [, name, text] = FIELD.exec(line) ?? [];
      if (text === undefined) throw new Error(`cannot read this line of a .po file: ${line}`);
      if (name !== undefined && fields.has(name)) {
        throw new Error(`${fields.get("msgctxt")}: no blank line between this text and the next`);
      }
      field = name ?? field;
      fields.set(field, (fields.get(field) ?? "") + JSON.parse(text));
    }
    const key = fields.get("msgctxt");
    const one = fields.get("msgid");
    const many = fields.get("msgid_plural");
    // The header has an empty msgid, an obsolete entry ("#~") has no field at all.
    if (one === undefined || (one === "" && key === undefined)) return [];
    if (key === undefined) throw new Error(`a text with no key (msgctxt): ${one}`);
    return [
      {
        key,
        english: many === undefined ? [one] : [one, many],
        forms: [...fields].flatMap(([name, text]) => (name.startsWith("msgstr") ? [text] : [])),
        fuzzy: lines.some((line) => /^#,.*\bfuzzy\b/.test(line)),
        kept: lines.filter((line) => /^#(?: |\||$)/.test(line)),
      },
    ];
  });
}

const formsOfEnglish = (text: Text): string[] =>
  typeof text === "string" ? [text] : [text.one ?? text.other, text.other];
const same = (a: readonly string[], b: readonly string[]): boolean =>
  a.length === b.length && a.every((text, i) => text === b[i]);
const holesOf = (text: string): string =>
  [...new Set([...text.matchAll(/\{\w+\}/g)].map(([hole]) => hole))].sort().join(" ");

export type Compiled = {
  readonly texts: Record<string, Text>;
  /** Not translated yet. This and the next two are shown in English. */
  readonly missing: string[];
  readonly fuzzy: string[];
  /** Translated from an English that has changed since. */
  readonly outOfDate: string[];
  /** Keys that English does not have: left out. */
  readonly unknown: string[];
};

/**
 * The texts that the client shows, and the ones that it does not. Throws when a
 * text that would be shown has other holes than the English or a wrong number of
 * plural forms, and when a key is there twice.
 */
export function compile(file: string, language: string, english: English): Compiled {
  const names = formsOf(language);
  const result: Compiled = { texts: {}, missing: [], fuzzy: [], outOfDate: [], unknown: [] };
  const seen = new Set<string>();
  for (const { key, english: from, forms, fuzzy } of readPo(file)) {
    const refuse = (why: string): never => {
      throw new Error(`${language}, ${key}: ${why}`);
    };
    if (seen.has(key)) refuse("the key is there twice");
    seen.add(key);
    const source = english[key];
    if (source === undefined) {
      result.unknown.push(key);
      continue;
    }
    const now = formsOfEnglish(source);
    if (fuzzy) result.fuzzy.push(key);
    else if (forms.length === 0 || forms.every((form) => form === "")) result.missing.push(key);
    else if (!same(from, now)) result.outOfDate.push(key);
    else {
      const wanted = now.length === 1 ? 1 : names.length;
      if (forms.length !== wanted) refuse(`${forms.length} plural form(s), expected ${wanted}`);
      if (forms.includes("")) {
        result.missing.push(key);
        continue;
      }
      const last = forms.at(-1) ?? "";
      // The last English form has every hole ("one message" can do without the number).
      const holes = holesOf(now.at(-1) ?? "");
      for (const form of forms) {
        if (holesOf(form) !== holes) refuse(`the holes are ${holesOf(form)}, expected ${holes}`);
      }
      result.texts[key] =
        now.length === 1
          ? last
          : { ...Object.fromEntries(names.map((name, i) => [name, forms[i]])), other: last };
    }
  }
  result.missing.push(...Object.keys(english).filter((key) => !seen.has(key)));
  return result;
}

const quote = (name: string, text: string): string => {
  const lines = text.split(/(?<=\n)/).map((line) => JSON.stringify(line));
  return lines.length > 1 ? [`${name} ""`, ...lines].join("\n") : `${name} ${lines.join("")}`;
};
const ids = (texts: readonly string[]): string[] =>
  texts.map((text, i) => quote(i === 0 ? "msgid" : "msgid_plural", text));

function newHeader(language: string, count: number): string {
  if (count !== 2) {
    throw new Error(`${language}: write the header with its Plural-Forms by hand, then run again`);
  }
  // The template has no language: it gets the rule of English.
  const zeroIsOne = new Intl.PluralRules(language || "en").select(0) === "one";
  return [
    'msgid ""',
    'msgstr ""',
    `"Language: ${language}\\n"`,
    '"MIME-Version: 1.0\\n"',
    '"Content-Type: text/plain; charset=UTF-8\\n"',
    '"Content-Transfer-Encoding: 8bit\\n"',
    `"Plural-Forms: nplurals=2; plural=${zeroIsOne ? "n > 1" : "n != 1"};\\n"`,
  ].join("\n");
}

/**
 * A `.po` file brought up to date with the English: new texts come in empty,
 * removed ones go, and where the English has changed the translation stays with
 * the mark "fuzzy" and the English that it was made from. The language "" is the
 * template, `messages.pot`.
 */
export function updatePo(
  file: string,
  language: string,
  source: {
    readonly english: English;
    /** The comment for the translator, by key. */
    readonly notes: ReadonlyMap<string, string>;
    /** The files that show the text, by key. */
    readonly places: ReadonlyMap<string, readonly string[]>;
  },
): string {
  const old = new Map(readPo(file).map((entry) => [entry.key, entry]));
  const count = language === "" ? 2 : formsOf(language).length;
  const header =
    /^(?:#.*\n)*msgid ""\nmsgstr ""\n(?:".*"\n?)*/.exec(file)?.[0].trimEnd() ??
    newHeader(language, count);
  const blocks = Object.entries(source.english).map(([key, text]) => {
    const now = formsOfEnglish(text);
    const wanted = now.length === 1 ? 1 : count;
    const was = old.get(key);
    const translated = was?.forms.some((form) => form !== "") === true;
    const fits = was?.forms.length === wanted;
    // A text that gained or lost its plural keeps the last form, the most general.
    const forms = fits
      ? was.forms
      : Array.from({ length: wanted }, () => was?.forms.at(-1) ?? "");
    const changed = translated && !(fits && same(was.english, now));
    const fuzzy = translated && (changed || was.fuzzy);
    // Changed twice: the translation still comes from the first English.
    const before =
      changed && !was.fuzzy
        ? ids(was.english).flatMap((id) => id.split("\n").map((line) => `#| ${line}`))
        : (was?.kept ?? []).filter((line) => fuzzy && line.startsWith("#|"));
    // This flag makes msgfmt, Poedit and Weblate compare the holes: "{nick}" is written as in Python.
    const flags = [
      ...(fuzzy ? ["fuzzy"] : []),
      ...(now.some((one) => holesOf(one) !== "") ? ["python-brace-format"] : []),
    ];
    const note = source.notes.get(key);
    return [
      ...(was?.kept ?? []).filter((line) => !line.startsWith("#|")),
      ...(note === undefined ? [] : [`#. ${note}`]),
      ...[...(source.places.get(key) ?? [])].sort().map((name) => `#: ${name}`),
      ...(flags.length === 0 ? [] : [`#, ${flags.join(", ")}`]),
      ...before,
      quote("msgctxt", key),
      ...ids(now),
      ...forms.map((form, i) => quote(now.length === 1 ? "msgstr" : `msgstr[${i}]`, form)),
    ].join("\n");
  });
  return `${[header, ...blocks].join("\n\n")}\n`;
}

/**
 * `file` with the texts that it has empty taken from `reviewed`, the same
 * language translated elsewhere: they go at the end, where `updatePo` finds
 * them. `left` are the keys that stay empty, because `reviewed` has no finished
 * translation for the English of today.
 */
export function adoptPo(
  file: string,
  language: string,
  reviewed: string,
  english: English,
): { readonly file: string; readonly left: string[] } {
  const left = compile(file, language, english).missing;
  const empty = new Set(left);
  const taken = reviewed.split(/\n\s*\n/).filter((block) => {
    const [entry] = readPo(block);
    const texts = entry === undefined ? {} : compile(block, language, english).texts;
    return Object.keys(texts).some((key) => empty.delete(key));
  });
  return { file: [file.trimEnd(), ...taken].join("\n\n"), left: [...empty] };
}
