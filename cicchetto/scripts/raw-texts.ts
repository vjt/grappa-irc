#!/usr/bin/env bun
// Issue 362 — the `bun run check` stage that holds the line on English texts
// written in the code. What counts, the exclusions and the reasoning are in
// `./raw-texts-core.ts`; this file is only the IO around them.
//
// Exit codes follow `rest-reads.ts`:
//   0  every file's count equals its pin, and biome's list has no stale entry
//   1  a count moved, or a file on biome's list has no text left
//   3  a control failed, the walk found nothing, or a file did not parse
import { existsSync, readFileSync } from "node:fs";
import { countIn, productionSources } from "./ratchet-core";
import {
  type Biome,
  EXCLUSIONS,
  PIN,
  rawTexts,
  runSelfTest,
  staleExceptions,
  verdict,
} from "./raw-texts-core";

const refuse = (why: string): never => {
  console.error(`raw-texts: ${why} — refusing a verdict`);
  process.exit(3);
};

const failures = runSelfTest();
if (failures.length > 0) refuse(`SELF-TEST FAILED\n  ${failures.join("\n  ")}\n`);

// The catalogue is where the texts belong.
const files = productionSources(".").filter((file) => !file.startsWith("src/locales/"));
if (files.length === 0) refuse("found NO production sources under src/");

let counts = new Map<string, number>();
let stale: string[] = [];
try {
  counts = countIn(".", files, (source, file) => rawTexts(source, file).length);
  const biome: Biome = JSON.parse(readFileSync("biome.json", "utf8"));
  stale = staleExceptions(biome, (file) =>
    existsSync(file) ? readFileSync(file, "utf8") : undefined,
  );
} catch (e) {
  refuse(e instanceof Error ? e.message : String(e));
}

const result = verdict(counts, PIN, EXCLUSIONS);
console.log(
  `raw-texts: ${files.length} production sources, ${result.total} raw text(s) in ` +
    `${Object.keys(PIN).length} files (pinned ${Object.values(PIN).reduce((a, b) => a + b, 0)})`,
);

if (!result.ok || stale.length > 0) {
  for (const line of result.lines) console.error(`  ${line}`);
  for (const file of stale) {
    console.error(`  ${file}: no text between tags left — take it out of the list in biome.json`);
  }
  console.error(
    "raw-texts: a text that a person reads goes in src/locales/en/ and is shown with t() or rich() " +
      "(issue 362). When a count went down, lower the file's pin in scripts/raw-texts-pin.json in " +
      "the same commit. A string that no person reads goes in EXCLUSIONS, with its reason.",
  );
  process.exit(1);
}
