import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import type { Plugin } from "vite";
import en from "../src/locales/en";
import push from "../src/locales/en/push";
import { compile } from "./po-core";

/**
 * Issue 362 — turns `it.po` into the module that `src/lib/i18n.ts` loads. The
 * build, the dev server and vitest all go through here, so a file that
 * `compile` refuses stops the three of them.
 */
export const poFiles = (): Plugin => ({
  name: "cicchetto-po-files",
  transform(code, id) {
    const language = /\/([\w-]+)\.po$/.exec(id)?.[1];
    if (language === undefined) return undefined;
    const { texts, ...left } = compile(code, language, en);
    // Never a failure: a new English text must not block anybody.
    const counts = Object.entries(left).map(([why, keys]) =>
      [`${why} ${keys.length}`, ...keys].join(" "),
    );
    this.info(`${language}: ${Object.keys(texts).length} texts; ${counts.join("; ")}`);
    return { code: `export default ${JSON.stringify(texts)};`, map: null };
  },
});

const PUSH_TEXTS = "virtual:push-texts";
// Not the prefix "push.": the settings have keys with it too.
const PUSH_KEYS = new Set(Object.keys(push));
const LOCALES = join(import.meta.dirname, "../src/locales");

/**
 * The same files for the service worker, which is one file and cannot load a
 * language when it needs it: one module with the texts of the notifications in
 * every language, and nothing else of the catalogue. No English, which is what
 * the server sends.
 */
export const pushTexts = (): Plugin => ({
  name: "cicchetto-push-texts",
  resolveId: (id) => (id === PUSH_TEXTS ? `\0${PUSH_TEXTS}` : undefined),
  load(id) {
    if (id !== `\0${PUSH_TEXTS}`) return undefined;
    const files = readdirSync(LOCALES).filter((name) => name.endsWith(".po"));
    const languages = files.map((name) => {
      const language = name.slice(0, -".po".length);
      const { texts } = compile(readFileSync(join(LOCALES, name), "utf8"), language, en);
      const ours = Object.entries(texts).filter(([key]) => PUSH_KEYS.has(key));
      return [language, Object.fromEntries(ours)];
    });
    return `export default ${JSON.stringify(Object.fromEntries(languages))};`;
  },
});
