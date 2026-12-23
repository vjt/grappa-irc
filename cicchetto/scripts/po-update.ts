#!/usr/bin/env bun
// Issue 362 — `bun run update:locales`: writes `messages.pot` and brings every
// `src/locales/*.po` up to date with the English. The rules are in
// `./po-core.ts`; this file is only the IO. A new language starts as an empty
// file, `src/locales/de.po`.
//
// `bun run update:locales <directory>` also fills the empty texts from the
// `it.po`, `fr.po`, … of that directory, which were translated and read before
// the code came to use them, and lists what is still empty. The container sees
// only `cicchetto/`, so the directory has to be in it for the time of the run.
import { readdirSync, readFileSync, writeFileSync } from "node:fs";
import en from "../src/locales/en";
import { adoptPo, updatePo } from "./po-core";
import { productionSources } from "./ratchet-core";

const LOCALES = "src/locales";
const reviewed = process.argv[2];
const read = (path: string): string => readFileSync(path, "utf8");

// The `//` lines directly above a key in the English files.
const notes = new Map<string, string>();
for (const name of readdirSync(`${LOCALES}/en`)) {
  for (const [, note = "", key = ""] of read(`${LOCALES}/en/${name}`).matchAll(
    /((?: *\/\/ .*\n)+) *"([^"]+)":/g,
  )) {
    notes.set(key, note.trim().replaceAll(/\s*\n?\s*\/\/ /g, " ").trim());
  }
}

const places = new Map<string, string[]>();
for (const file of productionSources(".")) {
  const keys = [...read(file).matchAll(/\b(?:t|rich)\(\s*"([^"]+)"/g)].map(([, key = ""]) => key);
  for (const key of new Set(keys)) places.set(key, [...(places.get(key) ?? []), file]);
}

const source = { english: en, notes, places };
writeFileSync(`${LOCALES}/messages.pot`, updatePo("", "", source));
for (const name of readdirSync(LOCALES).filter((file) => file.endsWith(".po"))) {
  const path = `${LOCALES}/${name}`;
  const language = name.slice(0, -".po".length);
  let file = read(path);
  if (reviewed !== undefined) {
    const adopted = adoptPo(file, language, read(`${reviewed}/${name}`), en);
    file = adopted.file;
    console.log(`${language}: ${adopted.left.length} still empty`, adopted.left.join(" "));
  }
  writeFileSync(path, updatePo(file, language, source));
}
