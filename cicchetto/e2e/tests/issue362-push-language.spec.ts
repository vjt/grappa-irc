// Issue 362 — a notification in the language of the page, in the real service
// worker of the real build.
//
// The texts are compiled into the worker, where no route of a test can change
// them, so this is real Italian and not the pseudo-language. The event goes into
// the live worker as `tapNotification` does it, and `showNotification` is
// recorded: a headless worker has no permission to show one. The payloads have
// the shape that `payload_test.exs` holds.
//
// Not reached here: the way of a push from grappa through a vendor.
// Chromium only: Playwright gives no hand on a WebKit service worker.

import { type BrowserContext, expect, type Page, test } from "@playwright/test";
import { awaitServiceWorkerActive } from "../fixtures/cicchettoPage";

type Shown = { title: string; body: string | undefined };

/** What the worker shows for `payload`. No page may be on the screen, or it shows nothing. */
async function shownFor(context: BrowserContext, payload: object): Promise<Shown[]> {
  const worker = context.serviceWorkers()[0] ?? (await context.waitForEvent("serviceworker"));
  return worker.evaluate(async (data) => {
    const scope = self as unknown as {
      registration: { showNotification: (title: string, options: { body?: string }) => unknown };
    };
    const shown: { title: string; body: string | undefined }[] = [];
    scope.registration.showNotification = async (title, options) => {
      shown.push({ title, body: options.body });
    };
    let work: Promise<unknown> = Promise.reject(new Error("the worker did not take the push"));
    work.catch(() => {});
    self.dispatchEvent(
      Object.assign(new Event("push"), {
        data: { json: () => data },
        waitUntil: (promise: Promise<unknown>) => {
          work = promise;
        },
      }),
    );
    await work;
    return shown;
  }, payload);
}

/** Starts the page in `language`, waits until the worker can know it, and leaves. */
async function visitIn(page: Page, language: string): Promise<void> {
  await page.goto("/login");
  await awaitServiceWorkerActive(page);
  await page.evaluate((code) => localStorage.setItem("cicchetto.language", code), language);
  await page.reload();
  await expect(page.locator("html")).toHaveAttribute("lang", language);
  await expect
    .poll(() => page.evaluate(async () => (await caches.match("/language"))?.text()))
    .toBe(language);
  await page.goto("about:blank");
}

const place = { tag: "azzurra:x", url: "/?network=azzurra&channel=bob" };
const INVITE = {
  ...place,
  title: "bob is inviting you to #grappa",
  body: "on azzurra",
  event: "invite",
  args: { nick: "bob", channel: "#grappa", network: "azzurra" },
};

test("issue 362 — a notification speaks the language of the last page, and always shows", async ({
  page,
  context,
}) => {
  await visitIn(page, "it");
  expect(await shownFor(context, INVITE)).toEqual([
    { title: "bob ti invita in #grappa", body: "su azzurra" },
  ]);
  // Our words change, the nick above them does not.
  expect(
    await shownFor(context, {
      ...place,
      title: "bob",
      body: "encrypted message",
      event: "encrypted",
      args: {},
    }),
  ).toEqual([{ title: "bob", body: "messaggio cifrato" }]);
  // A person wrote this: no event, and it stays as it came.
  const written = { title: "bob", body: "encrypted message" };
  expect(await shownFor(context, { ...place, ...written })).toEqual([written]);
  // An event of a newer server.
  const { title, body } = INVITE;
  expect(await shownFor(context, { ...INVITE, event: "not-yet" })).toEqual([{ title, body }]);

  await visitIn(page, "en");
  expect(await shownFor(context, INVITE)).toEqual([{ title, body }]);
});
