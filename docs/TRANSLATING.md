# Translating the web client

The web client is in English, German, Spanish, French and Italian. You can correct
a text, or add a language, without knowing the code.

## Correct a text

Each language is one file: `cicchetto/src/locales/it.po`, `fr.po`, `es.po`,
`de.po`. Open it on GitHub, press the pencil, search for the text that you saw,
change it, and propose the change. An editor for `.po` files, such as Poedit, reads
the same file. A text looks like this:

```
#. KILL, the IRC operator command; {reason} brings its own space and brackets
#: src/ScrollbackPane.tsx
#, python-brace-format
msgctxt "chat.killed"
msgid "*** {nick} killed {target}{reason}"
msgstr "*** {nick} killa {target}{reason}"
```

- **Change only `msgstr`.** `msgctxt` is the name of the text and `msgid` is the
  English that you translate. A wrong English is changed elsewhere: open an issue.
- `#.` is a note for you, and `#:` is the file that shows the text.
- **`{nick}` is a hole.** The client puts a value there. Keep every hole as it is
  written; you can move it in the sentence.
- **A text with a number has one line for each plural form**: `msgstr[0]` is for
  one, `msgstr[1]` for more. In French, zero takes `msgstr[0]`.
- Inside a text write `\"` for a quotation mark and `\n` for a new line. Leave the
  empty line between two texts.
- **These stay as they are:** commands (`/join`, `/mode`), names of IRC (`CTCP`,
  `NickServ`, `+o`), and codes of the server (`forbidden_vhost`).
- **The descriptions of the modes in Italian, French and Spanish are not ours**
  (`channelMode.…Desc`, `userMode.…Desc`). They are, word for word, the help files
  of the network's services. Correct them in `azzurra/services` first. The German
  ones are ours.
- The 64 names of the emoji that two people compare must all be different.

**What the pull request checks.** The job "cicchetto (types + lint + unit)" is red
when the file is broken, and its log names the text or the line:

```
nl, chat.killed: the holes are {nik} {reason} {target}, expected {nick} {reason} {target}
cannot read this line of a .po file: msgstr "a "b" c"
chat.join: no blank line between this text and the next
```

It is never red for a text that is not translated: the client shows that one in
English. Two tests quote translations, the units of time and size
(`formatLanguages.test.ts`) and the steps of the install page
(`InstallSplash.test.tsx`): if you change one of those, change it there too.

## When the English changes

The client then shows the new English until somebody translates it again. After
`update:locales` such a text has the mark `fuzzy`, and `#|` lines with the old
English. Correct `msgstr`, then delete the word `fuzzy` and the `#|` lines.

| command | what it does | who runs it |
|---|---|---|
| `scripts/bun.sh run update:locales` | brings every `.po` file up to date with the English | whoever starts to translate, and a release |
| `scripts/bun.sh run missing:locales` | lists what is left to do, for each language of the menu | the same people; a release waits until it lists nothing |

A pull request that only changes the English does not need either of them.

## Tone

| | Italian | French | Spanish | German |
|---|---|---|---|---|
| the reader is | tu | vous | tú | du |
| channel | canale | canal | canal | Channel |
| nick | nick | pseudo | nick | Nick |
| query | query | privé | privado | Query |
| away | away | absence | ausencia | Away; "Abwesenheit" in a sentence |
| encrypted chat | chat cifrata | discussion chiffrée | chat cifrado | verschlüsselter Chat |
| guest | ospite | invité | invitado | Gast |
| an event | present: "entra" | past: "a rejoint" | past: "ha entrado" | past: "hat … betreten" |

French has a no-break space before `:`, `;`, `?` and `!`. Keep a button as short as
the English when you can: it has to fit on a phone 320 pixels wide.

## Add a language

Six languages at most, English included, so **one place is free** and the owner of
the project chooses which. Ask in an issue first. The examples use Dutch, `nl`.

1. Create `cicchetto/src/locales/nl.po`, empty, and run `update:locales`. It fills
   the file with every text to translate. If it answers "write the header with its
   Plural-Forms by hand", the language has not two plural forms, as Polish: copy the
   first lines of `it.po`, change `Language` and `Plural-Forms`, and run it again.
2. Translate. `missing:locales` does not list the language yet.
   A page shows it when `localStorage["cicchetto.language"]` is `"nl"`.
3. When it is complete, add `"nl"` to `COMPLETE` in `cicchetto/src/lib/languages.ts`.
   The language is now in the menu, browsers get it by themselves, and
   `missing:locales` checks it.
4. Add its name to the list in `cicchetto/src/__tests__/SettingsDrawer.test.tsx`, the
   one test that is red without it. Add a row for the language in
   `formatLanguages.test.ts`, `i18n.test.ts` (numbers and lists) and
   `dateFormat.test.ts`: they are not red, but nothing else reads those texts.
5. Look at every screen: `E2E_LANGUAGE=nl`, described in [`TESTING.md`](TESTING.md).

Nothing else has to be done. The name in the menu, and the names of days and months,
come from the browser; the order of day and month is a setting of its own. The
notifications take their texts from the same file. The server accepts any code.

## For a developer

- A text that a person reads goes in `cicchetto/src/locales/en/`, in the file of its
  area, with a key. Put a `//` comment above it when the English alone does not say
  what it is: the translator reads it as `#.`.
- `t("chat.join")` gives a string, `t("members.members", { n })` fills a hole, and
  `rich(…)` takes components in the holes. A wrong key or hole does not compile.
  Never build a sentence from pieces: another language has another order.
- A text that depends on a number is `{ one: …, other: … }`, with the hole `{n}`.
- Numbers, lists, sizes, spans and dates go through `formatNumber`, `formatList` and
  the modules that [`TESTING.md`](TESTING.md) names, never through `Intl` directly.
- `run check` is red on an English text written in the code. A string that nobody
  reads goes in `EXCLUSIONS` (`cicchetto/scripts/raw-texts-core.ts`), with the reason.
