// Issue 362 — the pseudo-language: English written with no plain letter in it
// and 40 % longer. A plain letter on the screen is then a text that did not come
// from the catalogue, and a text that does not fit is one that German will not
// fit either.
//
// Nothing of this is in the client. A test stores "it" as the language and
// answers the request for the Italian chunk with the pseudo catalogue. If the
// request is not caught, real Italian shows, which has plain letters: red.
import { expect, type Page } from "@playwright/test";
// `cicchetto/src/locales`, which compose.yaml mounts read-only for the runner.
import en from "../../src/locales/en";

const PLAIN = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
const MARKED = [..."åƀçđéƒĝĥîĵķļɱñöþʠŕšţûṽŵẋýžÅƁÇĐÉƑĜĤÎĴĶĻṀÑÖÞǪŔŠŢÛṼŴẊÝŽ"];

/**
 * `text` in the pseudo-language, with its `{holes}` untouched. Each word grows by
 * itself: one long tail would be a word that no language has, and would not wrap.
 */
function pseudo(text: string): string {
  const longer = (word: string): string =>
    word.replace(/[a-zA-Z]/g, (c) => MARKED[PLAIN.indexOf(c)] ?? c) +
    "~".repeat(Math.ceil(word.length * 0.4));
  return `[${text.replace(/\{\w+\}|[^\s{}]+/g, (word) => (word.startsWith("{") ? word : longer(word)))}]`;
}

/** Makes the next page load speak the pseudo-language. Call it before `page.goto`, once in a context. */
export async function speakPseudo(page: Page): Promise<void> {
  const texts = JSON.stringify(en, (_key, value) =>
    typeof value === "string" ? pseudo(value) : value,
  );
  await page.addInitScript(() => localStorage.setItem("cicchetto.language", "it"));
  // The first load of a fresh context has no service worker yet, so the route
  // sees the request (docs/TESTING.md, "Three traps").
  await page.route(/\/assets\/it-[\w-]+\.js$/, (route) =>
    route.fulfill({ contentType: "text/javascript", body: `export default ${texts};` }),
  );
}

/**
 * Every text of the page is in the pseudo-language, and nothing under `root`
 * leaves the screen or its own box sideways. `names` are the elements whose
 * text is the same in every language.
 */
export async function expectAllPseudo(page: Page, root: string, names: string): Promise<void> {
  const seen = await page.evaluate(
    ({ root, names }) => {
      const texts: string[] = [];
      const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node !== null; node = walker.nextNode()) {
        const parent = node.parentElement;
        if (parent === null || parent.closest(`${names}, script, style, noscript`)) continue;
        texts.push(node.textContent ?? "");
      }
      for (const el of document.body.querySelectorAll("*")) {
        for (const name of ["title", "alt", "placeholder", "aria-label", "aria-description"]) {
          const value = el.getAttribute(name);
          if (value !== null) texts.push(value);
        }
      }
      const width = document.documentElement.clientWidth;
      const tooWide = [...document.querySelectorAll<HTMLElement>(`${root}, ${root} *`)]
        .filter((el) => {
          const { left, right } = el.getBoundingClientRect();
          return left < -1 || right > width + 1 || el.scrollWidth > el.clientWidth + 1;
        })
        // An inline element has no box of its own to overflow.
        .filter((el) => getComputedStyle(el).display !== "inline")
        .map((el) => `<${el.tagName.toLowerCase()} class="${el.className}">`);
      return { texts, tooWide };
    },
    { root, names },
  );
  expect(seen.texts.filter((text) => /[a-zA-Z]/.test(text))).toEqual([]);
  // The check above is also true of an empty page.
  expect(seen.texts.join("")).toContain("~");
  expect(seen.tooWide).toEqual([]);
}
