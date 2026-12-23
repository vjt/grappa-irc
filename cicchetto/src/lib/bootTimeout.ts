/**
 * How long the start of the page waits for one answer: each attempt of
 * `bootFetch`, and the texts of the language (`i18n.ts`).
 *
 * In a file of its own because every module with a text runs after `i18n.ts`.
 * If that one imported `bootFetch.ts`, no module behind it could have a text.
 */
export const BOOT_FETCH_TIMEOUT_MS = 8_000;
