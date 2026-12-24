// Issue 362 — the pseudo-language: English written with no plain letter in it
// and 40 % longer. A plain letter on the screen is then a text that did not come
// from the catalogue, and a text that does not fit is one that German will not
// fit either.
//
// Nothing of this is in the client. A test stores "it" as the language and
// answers the request for the Italian chunk with the pseudo catalogue. If the
// request is not caught, real Italian shows, which has plain letters: red.
//
// `E2E_LANGUAGE=de scripts/integration.sh …` lets the same scenes speak a real
// language. That every text comes from the catalogue is what the pseudo-language
// says, so there the texts are not read: the scenes check what fits, and leave a
// picture of each moment in `test-results/look/` for a person to look at.
//
// The checks are soft: a scene goes on after a finding, and one run shows them
// all. So never call them inside `toPass`, which would not try again.
import { mkdirSync, writeFileSync } from "node:fs";
import { expect, type Page, test } from "@playwright/test";
// `cicchetto/src/locales`, which compose.yaml mounts read-only for the runner.
import en from "../../src/locales/en";

/** A language of the client, or nothing for the pseudo-language. */
const REAL = process.env.E2E_LANGUAGE || undefined;
/** The language that the page is told to have: the pseudo-language takes the place of Italian. */
export const SPOKEN = REAL ?? "it";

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

/** Makes the next page load speak the pseudo-language, or `E2E_LANGUAGE`. Call it before `page.goto`, once in a context. */
export async function speakPseudo(page: Page): Promise<void> {
  await page.addInitScript(
    (language) => localStorage.setItem("cicchetto.language", language),
    SPOKEN,
  );
  if (REAL !== undefined) return;
  const texts = JSON.stringify(en, (_key, value) =>
    typeof value === "string" ? pseudo(value) : value,
  );
  // The first load of a fresh context has no service worker yet, so the route
  // sees the request (docs/TESTING.md, "Three traps").
  await page.route(/\/assets\/it-[\w-]+\.js$/, (route) =>
    route.fulfill({ contentType: "text/javascript", body: `export default ${texts};` }),
  );
}

const looked = new Map<string, { count: number; last: string }>();

/**
 * A picture of the page in a real language. A box under or around `root` that
 * scrolls is shown whole: the window grows for the time of the picture.
 */
async function look(page: Page, root: string): Promise<void> {
  if (REAL === undefined) return;
  const { project, testId, titlePath } = test.info();
  const size = page.viewportSize();
  const hidden = await page.evaluate(
    (root) =>
      Math.max(
        0,
        ...[...document.querySelectorAll(`:is(${root}), :is(${root}) *, :has(:is(${root}))`)]
          .filter((el) => /auto|scroll/.test(getComputedStyle(el).overflowY))
          .map((el) => el.scrollHeight - el.clientHeight),
      ),
    root,
  );
  const grow = size !== null && hidden > 0;
  if (grow) await page.setViewportSize({ ...size, height: Math.min(size.height + hidden, 3_000) });
  const picture = await page.screenshot({ animations: "disabled" });
  if (grow) await page.setViewportSize(size);

  const { count, last } = looked.get(testId) ?? { count: 0, last: "" };
  const bytes = picture.toString("base64");
  if (bytes === last) return; // two checks of one moment
  looked.set(testId, { count: count + 1, last: bytes });
  const scene = titlePath
    .slice(1)
    .join(" ")
    .replace(/[^\w]+/g, "-");
  const folder = `test-results/look/${REAL}/${project.name}`;
  mkdirSync(folder, { recursive: true });
  writeFileSync(`${folder}/${scene}-${String(count).padStart(2, "0")}.png`, picture);
}

/** `names` are the elements whose text is the same in every language. */
type NotTranslated = { names: string; values: string[] };

/**
 * Every text of the page is in the pseudo-language, and nothing under `root`
 * leaves the screen or its own box sideways.
 */
export async function expectAllPseudo(page: Page, root: string, names: string): Promise<void> {
  await expectPseudoTexts(page, "body", { names, values: [] });
  await expectFits(page, root, names);
}

/** The same under `root` alone, for a screen that stands beside others still in English. */
export async function expectPseudoUnder(
  page: Page,
  root: string,
  same: NotTranslated,
): Promise<void> {
  await expectPseudoTexts(page, root, same);
  await expectFits(page, root, same.names);
}

/**
 * The texts under `root`, wherever they are: a bar that scrolls sideways has some
 * out of the screen on purpose. `values` (a network, a nick, a channel) are taken
 * out of a text before it is read: they fill the holes of translated texts.
 */
export async function expectPseudoTexts(
  page: Page,
  root: string,
  { names, values }: NotTranslated,
): Promise<void> {
  await look(page, root);
  if (REAL !== undefined) return;
  const seen = await page.evaluate(
    ({ root, names }) => {
      const texts: string[] = [];
      for (const el of document.querySelectorAll(`:is(${root}), :is(${root}) *`)) {
        if (el.closest(`:is(${names}), script, style, noscript`)) continue;
        for (const node of el.childNodes) {
          if (node.nodeType === Node.TEXT_NODE) texts.push(node.textContent ?? "");
        }
        for (const name of ["title", "alt", "placeholder", "aria-label", "aria-description"]) {
          const value = el.getAttribute(name);
          if (value !== null) texts.push(value);
        }
      }
      return texts;
    },
    { root, names },
  );
  // The longest first: a nick can be a piece of another value.
  const known = [...values].sort((a, b) => b.length - a.length);
  const texts = seen.map((text) => known.reduce((left, v) => left.replaceAll(v, ""), text));
  expect.soft(texts.filter((text) => /[a-zA-Z]/.test(text))).toEqual([]);
  // The check above is also true of an empty page.
  expect.soft(texts.join("")).toContain("~");
}

/**
 * Nothing under `root` leaves the screen or its own box sideways. One of the
 * `names` may end in an ellipsis, as it does in English; a translated text may not.
 */
export async function expectFits(page: Page, root: string, names: string): Promise<void> {
  await look(page, root);
  const tooWide = await page.evaluate(
    ({ root, names }) => {
      const width = document.documentElement.clientWidth;
      return (
        [...document.querySelectorAll<HTMLElement>(`:is(${root}), :is(${root}) *`)]
          // `.sr-only` is a box of 1 px on purpose.
          .filter((el) => !el.closest(".sr-only"))
          // The count of the "next unread" button hangs over this box's corner on
          // purpose (issue 280), and the numbers of the console are one row that
          // clips, so that it never costs a second line. What is in them is checked.
          .filter((el) => !el.matches(".scrollback-float-stack, .admin-overview-stats"))
          .filter((el) => {
            // Two boxes of the console scroll sideways on purpose: the strip of the
            // tabs, and a table on a desktop. Below 900 px a table must fit.
            const pan = el.closest(width < 900 ? ".adm-nav" : ".adm-table-wrap");
            if (el === pan || el.matches(".adm-nav-group-label")) return false;
            const { left, right } = el.getBoundingClientRect();
            if (pan === null && (left < -1 || right > width + 1)) return true;
            // A field scrolls what is typed in it. Its placeholder has to fit.
            if (el instanceof HTMLInputElement && el.value !== "") return false;
            const shortened = el.matches(names) && getComputedStyle(el).textOverflow === "ellipsis";
            return !shortened && el.scrollWidth > el.clientWidth + 1;
          })
          // An inline element has no box of its own to overflow, and the browser
          // shortens the text of a closed <select> with an ellipsis by itself.
          .filter((el) => getComputedStyle(el).display !== "inline" && el.tagName !== "SELECT")
          .map((el) => `<${el.tagName.toLowerCase()} class="${el.className}">`)
      );
    },
    { root, names },
  );
  expect.soft(tooWide).toEqual([]);
}
