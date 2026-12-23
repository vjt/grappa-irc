// Issue 2778 — the login page in a browser always offers "Install app".
//
// "Continue from browser" is stored for good, so without this button the install
// page never comes back in that browser. The button opens the same page over the
// login, which stays mounted under it with all that was typed.
//
// Titles with `@webkit` run on the iPhone project, the others on chromium.

import { expect, type Locator, type Page, test } from "@playwright/test";
import {
  ANDROID_UA,
  type FakeBrowser,
  IPHONE_UA,
  offerInstall,
  pretendBrowser,
  refuseInstall,
} from "../fixtures/installPage";

const SPLASH = ".install-splash";
const STEPS = "[data-testid=install-ios-steps]";
const LINES = "[data-testid=install-android-lines]";
const PROMPT = ".install-splash-primary";

const install = (page: Page): Locator =>
  page.locator(".login-form").getByRole("button", { name: "Install app", exact: true });
const goOn = (page: Page) => page.locator(".install-splash-secondary").click();

const openLogin = async (page: Page, browser: FakeBrowser): Promise<void> => {
  await pretendBrowser(page, browser);
  await page.addInitScript(() => localStorage.setItem("cic.installChoice", "browser"));
  await page.goto("/login");
  await expect(page.locator("#login-identifier")).toBeVisible({ timeout: 10_000 });
  await expect(page.locator(SPLASH)).toHaveCount(0);
};

for (const tag of ["", "@webkit "]) {
  test.describe(`${tag}issue 2778 — "Install app" on the login page`, () => {
    test.describe("on an iPhone", () => {
      test.use({ userAgent: IPHONE_UA, viewport: { width: 390, height: 664 } });

      test("opens the steps, and the login comes back as it was", async ({ page }) => {
        await openLogin(page, { touchPoints: 5, installable: false });
        await page.locator("#login-identifier").fill("alice");
        await page.locator("#login-password").fill("secret");
        await page.locator(".login-advanced-toggle").click();
        await page.locator("#login-realname").fill("Alice A.");
        await page.locator("#login-incognito").check();

        await install(page).click();
        await expect(page.locator(STEPS)).toBeVisible();
        // Not in a field below: on a phone that keeps the keyboard over the steps.
        await expect(page.locator(SPLASH)).toBeFocused();
        await goOn(page);

        await expect(page.locator(SPLASH)).toHaveCount(0);
        await expect(page.locator("#login-identifier")).toHaveValue("alice");
        await expect(page.locator("#login-password")).toHaveValue("secret");
        await expect(page.locator("#login-realname")).toHaveValue("Alice A.");
        await expect(page.locator("#login-incognito")).toBeChecked();
        await expect(install(page)).toBeFocused();
      });
    });

    test.describe("with an install prompt", () => {
      test.use({ userAgent: ANDROID_UA, viewport: { width: 412, height: 839 } });

      test("offers it, then the lines after a refusal, then a new one", async ({ page }) => {
        await openLogin(page, { touchPoints: 5, installable: true });
        await page.locator("#login-identifier").fill("alice");

        await install(page).click();
        await expect(page.locator(PROMPT)).toBeEnabled();
        await page.locator(PROMPT).click();
        await expect(page.locator(PROMPT)).toBeDisabled();
        await refuseInstall(page);
        await expect(page.locator(LINES)).toBeVisible();
        await goOn(page);
        await expect(page.locator("#login-identifier")).toHaveValue("alice");

        // The event is spent: no button that does nothing.
        await install(page).click();
        await expect(page.locator(LINES)).toBeVisible();
        await expect(page.locator(PROMPT)).toHaveCount(0);
        await goOn(page);
        await expect(page.locator(SPLASH)).toHaveCount(0);

        // A new one that came while the page was closed.
        await offerInstall(page);
        await install(page).click();
        await expect(page.locator(PROMPT)).toBeEnabled();
        await page.locator(PROMPT).click();
        await refuseInstall(page);
        await expect(page.locator(LINES)).toBeVisible();
        await goOn(page);
        await expect(page.locator("#login-identifier")).toHaveValue("alice");
      });
    });

    test.describe("320 px wide, as low as with the keyboard open", () => {
      test.use({ userAgent: IPHONE_UA, viewport: { width: 320, height: 300 } });

      test("comes after the login button, which moves for nobody", async ({ page }) => {
        await openLogin(page, { touchPoints: 5, installable: false });
        const connect = page.locator(".login-form button[type=submit]");
        const top = () => connect.evaluate((el) => el.getBoundingClientRect().top);
        await expect(install(page)).toBeAttached();
        const withButton = await top();
        const box = await install(page).evaluate((el) => {
          const { left, right, top, height } = el.getBoundingClientRect();
          return { left, right, top, height };
        });
        expect(box.top).toBeGreaterThan(withButton);
        expect(box.height).toBeGreaterThanOrEqual(44);
        expect(box.left).toBeGreaterThanOrEqual(0);
        expect(box.right).toBeLessThanOrEqual(320);
        await install(page).evaluate((el) => {
          el.style.display = "none";
        });
        expect(await top()).toBe(withButton);
        await connect.scrollIntoViewIfNeeded();
        await expect(connect).toBeInViewport({ ratio: 1 });
      });
    });
  });
}

test("@webkit issue 2778 — the installed app has no such button", async ({ page }) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, "standalone", { value: true, configurable: true });
  });
  await page.goto("/login");
  await expect(page.locator("#login-identifier")).toBeVisible({ timeout: 10_000 });
  await expect(install(page)).toHaveCount(0);
});
