#!/usr/bin/env bun
// Issue 362 — `bun run missing:locales`: what is left to translate, for each
// language that a browser gets by itself. Exit 1 when there is something. It is
// for a translator, and for a release before its tag (`docs/OPERATIONS.md`); no
// test and no CI job runs it, because a new English text must not block anybody.
import { readFileSync } from "node:fs";
import { COMPLETE } from "../src/lib/languages";
import en from "../src/locales/en";
import { compile } from "./po-core";

for (const language of COMPLETE.slice(1)) {
  const file = readFileSync(`src/locales/${language}.po`, "utf8");
  const { missing, fuzzy, outOfDate } = compile(file, language, en);
  const count = missing.length + fuzzy.length + outOfDate.length;
  console.log(`${language}: ${count === 0 ? "every text is translated" : `${count} to do`}`);
  for (const [why, keys] of Object.entries({
    "not translated": missing,
    "fuzzy, to confirm": fuzzy,
    "the English has changed": outOfDate,
  })) {
    for (const key of keys) console.log(`  ${key} (${why})`);
  }
  if (count > 0) process.exitCode = 1;
}
