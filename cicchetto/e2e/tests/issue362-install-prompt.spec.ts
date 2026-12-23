// Issue 362 — the install button on a page that waits for its language.
//
// Chrome fires `beforeinstallprompt` once, soon after the load. The texts of a
// language other than English are a download of their own, and the whole
// application waits for it: an event that comes in the meantime has to be kept.
import { expect, test } from "@playwright/test";

test("issue 362 — an install event during the load of the language is not lost", async ({
  page,
}) => {
  await page.addInitScript(() => {
    localStorage.setItem("cicchetto.language", "it");
    // Only the event of this test counts, not one of the browser's own.
    window.addEventListener(
      "beforeinstallprompt",
      (e) => {
        if (e.isTrusted) e.stopImmediatePropagation();
      },
      true,
    );
  });
  let release = (): void => {};
  const held = new Promise<void>((resolve) => {
    release = resolve;
  });
  await page.route(/\/assets\/it-[\w-]+\.js$/, async (route) => {
    await held;
    await route.continue();
  });

  const asked = page.waitForRequest(/\/assets\/it-[\w-]+\.js$/);
  // Not the `load` event: the page does not finish loading while the file is held.
  await page.goto("/", { waitUntil: "commit" });
  await asked;
  await expect(page.locator(".install-splash")).toHaveCount(0);
  await page.evaluate(() => {
    const event = Object.assign(new Event("beforeinstallprompt", { cancelable: true }), {
      prompt: () => Promise.resolve(),
      platforms: ["web"],
    });
    window.dispatchEvent(event);
  });
  release();

  const install = page.locator(".install-splash-primary");
  await expect(install).toHaveText("Installa l'app");
  await expect(install).toBeEnabled();
});
