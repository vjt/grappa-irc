import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { build } from "vite";
import { afterAll, beforeAll, expect, it, vi } from "vitest";

// Issue 2774 — the pictures of the install page in the BUILT client. A phone
// downloads them when it shows that page, and only then: they must be neither
// inside a script (where Vite writes a file under 4 kB) nor in the precache
// list of the service worker. This builds the client with its real
// configuration.

const dist = mkdtempSync(join(tmpdir(), "cicchetto-install-"));
const read = (name: string): string => readFileSync(join(dist, name), "utf8");

beforeAll(async () => {
  vi.stubEnv("GRAPPA_VERSION", "0.0.0");
  vi.stubEnv("GRAPPA_CREDITS", "{}");
  const { default: config } = await import("../../vite.config");
  await build({
    ...config,
    configFile: false,
    logLevel: "error",
    build: { ...config.build, outDir: dist, emptyOutDir: true },
  });
}, 120_000);

afterAll(() => {
  vi.unstubAllEnvs();
  rmSync(dist, { recursive: true, force: true });
});

it("every picture is a file of its own", () => {
  const built = readdirSync(join(dist, "assets")).filter((name) => name.endsWith(".webp"));
  const names = built.map((name) => /^(ios-.+)-[\w-]{8}\.webp$/.exec(name)?.[1]);
  expect(names.sort()).toEqual(["ios-1-bar", "ios-1-share", "ios-2", "ios-3"]);
});

it("no picture is in the precache list of the service worker", () => {
  const worker = read("service-worker.js");
  const main = /src="\/(assets\/index-[\w-]+\.js)"/.exec(read("index.html"))?.[1];
  expect(main).toBeDefined();
  // The list is there, with the main chunk in it.
  expect(worker).toContain(main);
  expect(worker).not.toMatch(/ios-\d/);
});
