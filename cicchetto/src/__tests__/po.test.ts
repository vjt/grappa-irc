import { describe, expect, it } from "vitest";
import { adoptPo, compile, type English, formsOf, readPo, updatePo } from "../../scripts/po-core";

// Issue 362 — the `.po` reader, the refusals of the build and the update
// script. All three are build code: nothing here reaches the browser.

const ENGLISH: English = {
  "login.submit": "Log in",
  "chat.unread": { one: "{n} unread message", other: "{n} unread messages" },
  "chat.join": "* {nick} has joined {channel}",
};

const entry = (...lines: string[]) => lines.join("\n");
const submit = (msgstr: string) =>
  entry('msgctxt "login.submit"', 'msgid "Log in"', `msgstr "${msgstr}"`);
const unread = (...forms: string[]) =>
  entry(
    'msgctxt "chat.unread"',
    'msgid "{n} unread message"',
    'msgid_plural "{n} unread messages"',
    ...forms.map((form, i) => `msgstr[${i}] "${form}"`),
  );
const join = (msgstr: string) =>
  entry('msgctxt "chat.join"', 'msgid "* {nick} has joined {channel}"', `msgstr "${msgstr}"`);
const file = (...entries: string[]) => `${entries.join("\n\n")}\n`;

const COMPLETE = file(
  submit("Accedi"),
  unread("{n} messaggio non letto", "{n} messaggi non letti"),
  join("* in {channel} è entrato {nick}"),
);

describe("readPo", () => {
  it("reads the key, the English, every plural form and the flags", () => {
    expect(readPo(file(`#, fuzzy, python-brace-format\n${unread("uno", "molti")}`))).toEqual([
      {
        key: "chat.unread",
        english: ["{n} unread message", "{n} unread messages"],
        forms: ["uno", "molti"],
        fuzzy: true,
        kept: [],
      },
    ]);
  });

  it("joins a text that is split over several lines and unescapes it", () => {
    const split = entry('msgctxt "a"', 'msgid ""', '"one \\"two\\"\\n"', '"three"', 'msgstr "x"');
    expect(readPo(split)[0]?.english).toEqual(['one "two"\nthree']);
  });

  it("skips the header and the entries that gettext keeps as obsolete", () => {
    const obsolete = '#~ msgctxt "old"\n#~ msgid "Old"\n#~ msgstr "Vecchio"';
    expect(readPo(file('msgid ""\nmsgstr ""\n"Language: it\\n"', obsolete))).toEqual([]);
  });

  it("refuses a line that it cannot read, instead of dropping the text", () => {
    expect(() => readPo('msgctxt "a"\nmsgid "A"\nmsgstr "unclosed')).toThrow(/unclosed/);
  });

  it("names the line that has a bare quotation mark in the text", () => {
    expect(() => readPo('msgctxt "a"\nmsgid "A"\nmsgstr "a "b" c"')).toThrow(/a "b" c/);
  });

  it("refuses two entries with no blank line between them", () => {
    expect(() => readPo(`${submit("Accedi")}\n${join("x")}`)).toThrow(/login\.submit/);
  });
});

describe("formsOf", () => {
  it("names the forms that whole numbers use, in the order of gettext", () => {
    expect(formsOf("it")).toEqual(["one", "other"]);
    expect(formsOf("fr")).toEqual(["one", "other"]);
    expect(formsOf("pl")).toEqual(["one", "few", "many"]);
  });
});

describe("compile", () => {
  it("gives every text of a complete file and nothing to list", () => {
    expect(compile(COMPLETE, "it", ENGLISH)).toEqual({
      texts: {
        "login.submit": "Accedi",
        "chat.unread": { one: "{n} messaggio non letto", other: "{n} messaggi non letti" },
        "chat.join": "* in {channel} è entrato {nick}",
      },
      missing: [],
      fuzzy: [],
      outOfDate: [],
      unknown: [],
    });
  });

  it("gives the last form as `other` to a language that does not call it so", () => {
    const { texts } = compile(file(unread("{n} a", "{n} b", "{n} c")), "pl", ENGLISH);
    expect(texts["chat.unread"]).toEqual({
      one: "{n} a",
      few: "{n} b",
      many: "{n} c",
      other: "{n} c",
    });
  });

  it("leaves out and lists a text that is empty, absent, fuzzy, out of date or unknown", () => {
    const old = entry('msgctxt "chat.join"', 'msgid "{nick} joined"', 'msgstr "{nick} entra"');
    const gone = entry('msgctxt "gone"', 'msgid "Gone"', 'msgstr "Andato"');
    expect(compile(file(`#, fuzzy\n${submit("Entra")}`, old, gone), "it", ENGLISH)).toEqual({
      texts: {},
      missing: ["chat.unread"],
      fuzzy: ["login.submit"],
      outOfDate: ["chat.join"],
      unknown: ["gone"],
    });
    expect(compile(file(submit("")), "it", ENGLISH).missing).toContain("login.submit");
  });

  it("leaves a plural out when one of its forms is empty", () => {
    expect(compile(file(unread("{n} messaggio", "")), "it", ENGLISH).missing).toContain(
      "chat.unread",
    );
  });

  it.each([
    ["a missing hole", join("{nick} è entrato"), /it, chat\.join: .*channel/],
    ["a misspelt hole", join("{nik} è entrato in {channel}"), /it, chat\.join: .*nik/],
    ["a hole missing from one plural form", unread("un messaggio", "{n} messaggi"), /chat\.unread/],
    ["one plural form too few", unread("{n} messaggi"), /it, chat\.unread: 1 plural form/],
    ["one plural form too many", unread("{n} a", "{n} b", "{n} c"), /chat\.unread: 3 plural form/],
    ["the same key twice", file(submit("Accedi"), submit("Entra")), /login\.submit.*twice/],
  ])("refuses %s, naming the language and the key", (_name, text, message) => {
    expect(() => compile(text, "it", ENGLISH)).toThrow(message);
  });

  it("does not check the holes of a text that is out of date or fuzzy", () => {
    const old = entry('msgctxt "chat.join"', 'msgid "{who} joined"', 'msgstr "{who} entra"');
    expect(() => compile(old, "it", ENGLISH)).not.toThrow();
    expect(() => compile(`#, fuzzy\n${join("boh")}`, "it", ENGLISH)).not.toThrow();
  });
});

describe("updatePo", () => {
  const NOTES = new Map([["login.submit", "The button of the login form."]]);
  const PLACES = new Map([["chat.join", ["src/B.tsx", "src/A.tsx"]]]);
  const update = (text: string, english = ENGLISH) =>
    updatePo(text, "it", { english, notes: NOTES, places: PLACES });

  it("writes an empty entry for every text, with its note, its files and its flag", () => {
    const text = update("");
    expect(compile(text, "it", ENGLISH).missing).toEqual(Object.keys(ENGLISH));
    expect(text).toContain('"Language: it\\n"');
    expect(text).toContain('#. The button of the login form.\nmsgctxt "login.submit"');
    expect(text).toContain(
      '#: src/A.tsx\n#: src/B.tsx\n#, python-brace-format\nmsgctxt "chat.join"',
    );
  });

  it("keeps every translation of a file that is up to date", () => {
    expect(compile(update(COMPLETE), "it", ENGLISH)).toEqual(compile(COMPLETE, "it", ENGLISH));
  });

  it("changes nothing the second time", () => {
    const changed = { ...ENGLISH, "login.submit": "Sign in" };
    const once = update(COMPLETE, changed);
    expect(update(once, changed)).toBe(once);
  });

  it("marks exactly the texts whose English changed, and keeps the English they came from", () => {
    const changed = { ...ENGLISH, "login.submit": "Sign in" };
    const text = update(COMPLETE, changed);
    expect(compile(text, "it", changed)).toMatchObject({
      fuzzy: ["login.submit"],
      missing: [],
      outOfDate: [],
    });
    expect(text).toContain(
      '#, fuzzy\n#| msgid "Log in"\nmsgctxt "login.submit"\nmsgid "Sign in"\nmsgstr "Accedi"',
    );
  });

  it.each([
    ["gains", "{n} messages", { one: "{n} message", other: "{n} messages" }, 2],
    ["loses", { one: "{n} message", other: "{n} messages" }, "{n} messages", 1],
  ])("keeps the translation, as fuzzy, of a text that %s its plural", (_, before, after, count) => {
    const forms =
      typeof before === "string"
        ? ['msgid "{n} messages"', 'msgstr "{n} messaggi"']
        : [
            'msgid "{n} message"',
            'msgid_plural "{n} messages"',
            'msgstr[0] "{n} messaggio"',
            'msgstr[1] "{n} messaggi"',
          ];
    const text = update(entry('msgctxt "x"', ...forms), { x: after });
    expect(compile(text, "it", { x: after }).fuzzy).toEqual(["x"]);
    const [kept] = readPo(text);
    expect(kept?.forms).toHaveLength(count);
    expect(kept?.forms.at(-1)).toBe("{n} messaggi");
  });

  it.each([
    ["", "n != 1"],
    ["it", "n != 1"],
    ["fr", "n > 1"],
    ["hi", "n > 1"],
  ])('writes in a new "%s" file the plural rule that the client uses', (language, rule) => {
    const text = updatePo("", language, { english: ENGLISH, notes: new Map(), places: new Map() });
    expect(text).toContain(`plural=${rule};`);
  });

  it("drops a text that English no longer has", () => {
    const gone = entry('msgctxt "gone"', 'msgid "Gone"', 'msgstr "Andato"');
    expect(update(file(COMPLETE.trimEnd(), gone))).not.toContain("Andato");
  });

  it("keeps the translator's header and comments", () => {
    const header = 'msgid ""\nmsgstr ""\n"Language: it\\n"\n"Last-Translator: a translator\\n"';
    const text = update(file(header, `# chosen with care\n${submit("Accedi")}`));
    expect(text).toContain('"Last-Translator: a translator\\n"');
    expect(text).toContain("# chosen with care\n");
  });

  it("gives back a text with quotes and line breaks as it was", () => {
    const english = { a: 'He said "no".\nTwice.' };
    const once = updatePo("", "it", { english, notes: new Map(), places: new Map() });
    expect(readPo(once)[0]?.english).toEqual([english.a]);
  });

  it("does not invent the plural rule of a language that has not two forms", () => {
    expect(() =>
      updatePo("", "pl", { english: ENGLISH, notes: new Map(), places: new Map() }),
    ).toThrow(/pl.*Plural-Forms/);
  });
});

describe("adoptPo", () => {
  const adopt = (text: string, reviewed: string, english = ENGLISH) => {
    const { file: filled, left } = adoptPo(text, "it", reviewed, english);
    const updated = updatePo(filled, "it", { english, notes: new Map(), places: new Map() });
    return { texts: compile(updated, "it", english).texts, left };
  };

  it("fills the texts that are absent or empty, plural forms included", () => {
    expect(adopt(file(submit("")), COMPLETE)).toEqual({
      texts: compile(COMPLETE, "it", ENGLISH).texts,
      left: [],
    });
  });

  it("never touches a text that is translated already", () => {
    expect(adopt(file(submit("Entra")), COMPLETE).texts["login.submit"]).toBe("Entra");
  });

  it("leaves empty, and lists, what is absent, empty, fuzzy or made from another English", () => {
    const reviewed = file(
      submit("Accedi"),
      unread("", ""),
      `#, fuzzy\n${join("{nick} {channel}")}`,
    );
    const english = { ...ENGLISH, "login.submit": "Sign in", "chat.part": "gone" };
    expect(adopt("", reviewed, english)).toEqual({ texts: {}, left: Object.keys(english) });
  });

  it("takes no key that English does not have", () => {
    const gone = entry('msgctxt "gone"', 'msgid "Gone"', 'msgstr "Andato"');
    expect(adoptPo(COMPLETE, "it", file(gone), ENGLISH).file).not.toContain("Andato");
  });
});
