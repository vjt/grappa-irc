import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { build } from "vite";
import { afterAll, beforeAll, expect, it } from "vitest";
import { poFiles } from "../../scripts/po-plugin";
import { shown } from "./helpers/translations";

// Issue 362 — the order in which the BUILT files run. `lib/i18n.ts` waits for
// its language at the top of the main chunk, and a constant made with `t` is
// right only if every module that has one runs after that. vitest evaluates
// modules one by one and cannot show it: here a real bundle runs, with a
// constant in the main chunk and one in a chunk that is loaded later.

const dir = mkdtempSync(join(tmpdir(), "cicchetto-i18n-"));
const i18n = JSON.stringify(resolve("src/lib/i18n.ts"));
let chunks: string[] = [];

beforeAll(async () => {
  const write = (name: string, code: string) => writeFileSync(join(dir, name), code);
  write("label.ts", `import { t } from ${i18n};\nexport const LABEL = t("login.verify");`);
  write("lazy.ts", `import { t } from ${i18n};\nexport const LAZY = t("login.back");`);
  write(
    "main.ts",
    `import { LABEL } from "./label";
     import("./lazy").then(({ LAZY }) => console.log(JSON.stringify([LABEL, LAZY])));`,
  );
  // What the module reads of a browser, before the bundle runs.
  write(
    "start.mjs",
    `globalThis.localStorage = { getItem: () => process.argv[2] };
     globalThis.document = { documentElement: {}, createElement: () => ({}) };
     await import("./dist/main.js");`,
  );
  const output = await build({
    configFile: false,
    logLevel: "error",
    root: dir,
    plugins: [poFiles()],
    build: {
      target: "es2022",
      modulePreload: false,
      rollupOptions: { input: join(dir, "main.ts"), output: { entryFileNames: "main.js" } },
    },
  });
  if (!("output" in output)) throw new Error("expected one bundle");
  chunks = output.output.map((chunk) => chunk.fileName);
});

afterAll(() => rmSync(dir, { recursive: true, force: true }));

const run = (language: string): unknown =>
  JSON.parse(
    execFileSync(process.execPath, [join(dir, "start.mjs"), language], { encoding: "utf8" }),
  );

it("puts the texts of Italian in a chunk of their own", () => {
  expect(chunks).toContainEqual(expect.stringMatching(/\/it-[\w-]+\.js$/));
});

it("gives a constant its Italian text, in the main chunk and in a lazy one", () => {
  expect(run("it")).toEqual([shown("it", "login.verify"), shown("it", "login.back")]);
});

it("gives a constant its English text when nothing is loaded", () => {
  expect(run("en")).toEqual(["Verify", "Back"]);
});
