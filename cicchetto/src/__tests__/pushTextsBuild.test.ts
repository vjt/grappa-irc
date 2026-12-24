import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { build } from "vite";
import { afterAll, beforeAll, expect, it } from "vitest";
import { pushTexts } from "../../scripts/po-plugin";
import type { PushTexts } from "../lib/pushWords";
import en from "../locales/en";
import push from "../locales/en/push";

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

it("has the notifications in the four languages, complete, and no other text", () => {
  expect(Object.keys(texts).sort()).toEqual(["de", "es", "fr", "it"]);
  for (const own of Object.values(texts)) {
    expect(Object.keys(own).sort()).toEqual(Object.keys(push).sort());
  }
  expect(texts.it?.["push.encrypted"]).toBe("messaggio cifrato");
});

it("shares no key with the settings, which have a push.* of their own", () => {
  expect(Object.keys(en)).toContain("push.addedAgo");
  expect(texts.it).not.toHaveProperty(["push.addedAgo"]);
});
