// Issue 362 — the language, for the two that need it: the page (`i18n.ts`) and
// the service worker, which writes the notifications. The worker cannot read
// localStorage, so the page leaves its language in a cache, as `shareTarget.ts`
// does the other way round. No text and no `document` here: the worker imports it.

/**
 * The languages of the menu in the settings, in its order, and the ones that a
 * browser gets without asking. A new language enters here when it is done, or
 * every browser in that language would get a half-translated page. After that a
 * new text shows in English until it is translated; `bun run missing:locales`
 * lists those, and a release waits for them.
 */
export const COMPLETE: readonly string[] = ["en", "de", "es", "fr", "it"];

/** The first language of the browser that is complete, or else English. */
export function browserLanguage(): string {
  const codes = navigator.languages.map((tag) => tag.split("-")[0] ?? "");
  return codes.find((code) => COMPLETE.includes(code)) ?? "en";
}

/** What `work` gives, or a rejection with a TimeoutError after `ms`. */
export async function inTime<T>(work: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new DOMException(undefined, "TimeoutError")), ms);
  });
  try {
    return await Promise.race([work, late]);
  } finally {
    clearTimeout(timer);
  }
}

const CACHE = "cic-language-v1";
const ENTRY = "/language";
/** How long a notification waits for the language before it shows without it. */
export const LANGUAGE_READ_MS = 1_000;

/**
 * Leaves the language of the page for the worker. Every start of a page calls
 * it: a refresh empties all the caches (`bundleHash.ts`), and another language
 * is another start. A failure costs the language of a notification, no more.
 */
export async function leaveLanguage(language: string): Promise<void> {
  // Not there on a page without https, nor in jsdom.
  if (typeof caches === "undefined") return;
  try {
    const cache = await caches.open(CACHE);
    await cache.put(ENTRY, new Response(language));
  } catch (error) {
    console.warn("[i18n] the service worker did not get the language:", error);
  }
}

/** The language of the last page that started, or that of the browser when no page left one. */
export async function leftLanguage(): Promise<string> {
  try {
    const read = caches.match(ENTRY, { cacheName: CACHE }).then((entry) => entry?.text());
    return (await inTime(read, LANGUAGE_READ_MS)) ?? browserLanguage();
  } catch (error) {
    console.warn("[i18n] the language of the page could not be read:", error);
    return browserLanguage();
  }
}
