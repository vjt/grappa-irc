// Issue 362 — the language of the person, which the server keeps, in a browser.
//
//   1. The login brings it: the page starts once more, in that language, and
//      then stays. A browser that keeps nothing gets no second start at all.
//   2. An invite link opened before that login is still there after it.
//   3. A language chosen on another device is a notice with a button. The page
//      does not reload by itself.
//
//   4. A choice in the settings starts the page again, and is there on a second
//      device. "browser language" gives it back to the browser.
//
// The starts are counted by an init script, which runs in every new document.
//
// Titles with `@webkit` run on the iPhone project, the others on chromium.

import type { Page } from "@playwright/test";
import {
  confirmModalBody,
  expectShellReady,
  loginAs,
  openSettingsDrawer,
  waitForUserTopicReady,
} from "../fixtures/cicchettoPage";
import { setDisplayPref } from "../fixtures/grappaApi";
import { NETWORK_SLUG } from "../fixtures/seedData";
import { specUser } from "../fixtures/specSubject";
import { expect, test } from "../fixtures/test";

const countStarts = (page: Page) =>
  page.addInitScript(() => {
    sessionStorage.setItem("starts", String(Number(sessionStorage.getItem("starts")) + 1));
  });
const starts = (page: Page) => page.evaluate(() => Number(sessionStorage.getItem("starts")));

const login = async (page: Page, url: string): Promise<void> => {
  await page.addInitScript(() => localStorage.setItem("cic.installChoice", "browser"));
  await page.goto(url);
  await page.locator("#login-identifier").fill(specUser().identifier);
  await page.locator("#login-password").fill(specUser().password);
  await page.locator(".login-form button[type=submit]").click();
  await expectShellReady(page);
  // The preferences are asked for next to the socket: a reload that they
  // started would be here by now.
  await waitForUserTopicReady(page, specUser().name);
};

const choose = async (page: Page, language: string): Promise<void> => {
  await openSettingsDrawer(page);
  await page.getByTestId("display-settings-entry").click();
  await page.getByTestId("language-select").selectOption(language);
};

for (const tag of ["", "@webkit "]) {
  test.describe(`${tag}issue 362 — the language chosen in the settings`, () => {
    test.use({ locale: "de-DE" });

    test("is on every device, until the choice goes back to the browser", async ({
      page,
      browser,
    }) => {
      const html = page.locator("html");
      await login(page, "/login");
      await expect(html).toHaveAttribute("lang", "de");

      const saved = page.waitForResponse(
        (r) => r.url().endsWith("/me/settings/display-prefs") && r.request().method() === "PUT",
      );
      await choose(page, "fr");
      await expect(html).toHaveAttribute("lang", "fr");
      await expectShellReady(page);
      await saved;

      const second = await browser.newContext({ locale: "es-ES" });
      try {
        const other = await second.newPage();
        await login(other, "/login");
        await expect(other.locator("html")).toHaveAttribute("lang", "fr");
      } finally {
        await second.close();
      }

      await choose(page, "auto");
      await expect(html).toHaveAttribute("lang", "de");
      await expectShellReady(page);
    });
  });

  test.describe(`${tag}issue 362 — the language that the server keeps`, () => {
    test.beforeEach(async ({ page }) => {
      await setDisplayPref(specUser().token, "language", "it");
      await countStarts(page);
    });

    test("comes with the login, for one more start of the page", async ({ page }) => {
      const answered = page.waitForResponse("**/me/settings/display-prefs");
      await login(page, "/login");
      await answered;
      await expect(page.locator("html")).toHaveAttribute("lang", "it");
      expect(await starts(page)).toBe(2);
      await expect(page.locator('[data-source="language-changed"]')).toHaveCount(0);
    });

    test("does not lose an invite link that waited for the login", async ({ page }) => {
      const channel = `#i362-${crypto.randomUUID().slice(0, 6)}`;
      await login(page, `/?go=${encodeURIComponent(`${NETWORK_SLUG}/${channel}`)}`);
      await expect(confirmModalBody(page)).toContainText(channel);
      await expect(page.locator("html")).toHaveAttribute("lang", "it");
      expect(await starts(page)).toBe(2);
      expect(new URL(page.url()).search).toBe("");
    });

    test("does not start the page again when the browser does not keep it", async ({ page }) => {
      // This key only: without its session in the storage cic loses the login.
      await page.addInitScript(() => {
        const { setItem } = Storage.prototype;
        Storage.prototype.setItem = function (key, value) {
          if (key !== "cicchetto.language") setItem.call(this, key, value);
        };
      });
      const answered = page.waitForResponse("**/me/settings/display-prefs");
      await login(page, "/login");
      await answered;
      await expect(page.locator("html")).toHaveAttribute("lang", "en");
      expect(await starts(page)).toBe(1);
    });

    test("is a notice when it was chosen on another device", async ({ page }) => {
      await loginAs(page, specUser());
      const notice = page.locator('.error-banner[data-source="language-changed"]');
      await expect(notice).toContainText("The language was changed on another device.");
      await expect(page.locator("html")).toHaveAttribute("lang", "en");
      expect(await starts(page)).toBe(1);

      await notice.getByRole("button", { name: "Reload", exact: true }).click();
      await expect(page.locator("html")).toHaveAttribute("lang", "it");
      await expectShellReady(page);
      await waitForUserTopicReady(page, specUser().name);
      expect(await starts(page)).toBe(2);
      await expect(notice).toHaveCount(0);
    });
  });
}
