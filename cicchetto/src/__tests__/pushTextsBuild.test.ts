import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { build } from "vite";
import { afterAll, beforeAll, expect, it } from "vitest";
import { pushTexts } from "../../scripts/po-plugin";
import { COMPLETE } from "../lib/languages";
import type { PushTexts } from "../lib/pushWords";
import en from "../locales/en";
import push from "../locales/en/push";
import { shown } from "./helpers/translations";

// Issue 362 — what the build of the service worker puts in the bundle.
const dir = mkdtempSync(join(tmpdir(), "cicchetto-push-texts-"));
let texts: PushTexts = {};

beforeAll(async () => {
  const main = join(dir, "main.ts");
  writeFileSync(main, 'import t from "virtual:push-texts";\nconsole.log(JSON.stringify(t));');
  await build({
    configFile: false,
    logLevel: "error",
    root: dir,
    plugins: [pushTexts()],
    build: {
      modulePreload: false,
      rollupOptions: { input: main, output: { entryFileNames: "main.mjs" } },
    },
  });
  const run = execFileSync(process.execPath, [join(dir, "dist/main.mjs")], { encoding: "utf8" });
  texts = JSON.parse(run);
});

afterAll(() => rmSync(dir, { recursive: true, force: true }));

it("has the notifications in every language of the menu, and no other text", () => {
  expect(Object.keys(texts)).toEqual(expect.arrayContaining(COMPLETE.slice(1)));
  for (const own of Object.values(texts)) {
    expect(Object.keys(own).filter((key) => !Object.hasOwn(push, key))).toEqual([]);
  }
  const key = "push.encrypted";
  expect(texts.it?.[key] ?? push[key]).toBe(shown("it", key));
});

it("shares no key with the settings, which have a push.* of their own", () => {
  expect(Object.keys(en)).toContain("push.addedAgo");
  expect(texts.it).not.toHaveProperty(["push.addedAgo"]);
});
