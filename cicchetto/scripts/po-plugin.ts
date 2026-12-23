import type { Plugin } from "vite";
import en from "../src/locales/en";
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
