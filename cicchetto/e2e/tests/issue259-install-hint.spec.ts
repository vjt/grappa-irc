// What the install page offers to each browser (issue 259, issue 2774).
//
// The order (InstallSplash.tsx): a captured `beforeinstallprompt` gives the
// button; an iPhone or an iPad gets three steps; Android gets three lines; the
// rest gets a hint. The arrow of issue 259 is gone: iOS 27 removed the button
// that it pointed at.
//
// Titles with `@webkit` run on the iPhone project, the others on chromium. No
// login: the page shows on the first visit of a fresh context.

import { expect, type Page, test } from "@playwright/test";
import {
  ANDROID_UA,
  expectNothingElse,
  IPHONE_UA,
  MAC_UA,
  openInstallPage,
  refuseInstall,
} from "../fixtures/installPage";

const STEPS = "[data-testid=install-ios-steps]";
const LINES = "[data-testid=install-android-lines]";
const HINT = ".install-splash-hint";
const BUTTON = ".install-splash-primary";

const expectOnly = async (page: Page, shown: string): Promise<void> => {
  await expect(page.locator(shown)).toBeVisible();
  for (const other of [STEPS, LINES, HINT, BUTTON].filter((name) => name !== shown)) {
    await expect(page.locator(other)).toHaveCount(0);
  }
  await expectNothingElse(page, [
    "install-splash-steps",
    "install-splash-hint",
    "install-splash-primary",
  ]);
};

const BROWSERS = [
  { name: "Safari on an iPhone", ua: IPHONE_UA, size: [390, 664], touchPoints: 5, shows: STEPS },
  {
    name: "Chrome on an iPhone",
    ua: IPHONE_UA.replace("Version/27.0", "CriOS/159.0.0.0"),
    size: [390, 664],
    touchPoints: 5,
    shows: STEPS,
  },
  { name: "an iPad", ua: MAC_UA, size: [820, 1180], touchPoints: 5, shows: STEPS },
  { name: "Android", ua: ANDROID_UA, size: [412, 839], touchPoints: 5, shows: LINES },
  { name: "a Mac", ua: MAC_UA, size: [1280, 800], touchPoints: 0, shows: HINT },
] as const;

for (const tag of ["", "@webkit "]) {
  test.describe(`${tag}issue 2774 — the install page`, () => {
    for (const { name, ua, size, touchPoints, shows } of BROWSERS) {
      test.describe(name, () => {
        test.use({ userAgent: ua, viewport: { width: size[0], height: size[1] } });

        test("gets what it needs, and nothing else", async ({ page }) => {
          const pictures: string[] = [];
          page.on("request", (request) => {
            if (request.url().endsWith(".webp")) pictures.push(request.url());
          });
          await openInstallPage(page, { touchPoints, installable: false });
          await expectOnly(page, shows);
          // Downloaded by who sees them, and by nobody else.
          await page.waitForLoadState("networkidle");
          expect(pictures).toHaveLength(shows === STEPS ? 4 : 0);
        });
      });
    }

    test.describe("Android with an install prompt", () => {
      test.use({ userAgent: ANDROID_UA, viewport: { width: 412, height: 839 } });

      test("gets the button, and the lines after a refusal", async ({ page }) => {
        await openInstallPage(page, { touchPoints: 5, installable: true });
        await expectOnly(page, BUTTON);
        await page.locator(BUTTON).click();
        await expect(page.locator(BUTTON)).toBeDisabled();
        await refuseInstall(page);
        await expectOnly(page, LINES);
      });
    });

    test.describe("with pictures that do not load", () => {
      test.use({ userAgent: IPHONE_UA, viewport: { width: 320, height: 568 } });

      test("keeps the sentences, inside the card", async ({ page }) => {
        let refused = 0;
        await page.route(/\.webp$/, (route) => {
          refused += 1;
          return route.abort();
        });
        await openInstallPage(page, { touchPoints: 5, installable: false });
        await expect.poll(() => refused).toBe(4);
        for (const step of await page.locator(`${STEPS} li`).all()) {
          await expect(step).toContainText(/Share|Home Screen|Web App/);
        }
        const outside = await page.locator(".install-splash-card").evaluate((card) => {
          const { left, right, top, bottom } = card.getBoundingClientRect();
          return [...card.querySelectorAll("*")].filter((el) => {
            const box = el.getBoundingClientRect();
            return box.left < left || box.right > right || box.top < top || box.bottom > bottom;
          }).length;
        });
        expect(outside).toBe(0);
        await page.locator(".install-splash-secondary").click();
        await expect(page.locator(".install-splash")).toHaveCount(0);
      });
    });

    test.describe("a phone of 320 x 568", () => {
      test.use({ userAgent: IPHONE_UA, viewport: { width: 320, height: 568 } });

      test("scrolls the card from its title to its last button", async ({ page }) => {
        await openInstallPage(page, { touchPoints: 5, installable: false });
        const splash = page.locator(".install-splash");
        const box = await splash.evaluate((el) => ({
          overflow: getComputedStyle(el).overflowY,
          hidden: el.scrollHeight - el.clientHeight,
          title: el.querySelector("h1")?.getBoundingClientRect().top ?? -1,
        }));
        expect(box.overflow).toBe("auto");
        expect(box.hidden).toBeGreaterThan(0);
        expect(box.title).toBeGreaterThanOrEqual(0);

        const last = splash.locator(".install-splash-secondary");
        await expect(last).not.toBeInViewport({ ratio: 1 });
        await splash.evaluate((el) => el.scrollTo(0, el.scrollHeight));
        await expect(last).toBeInViewport({ ratio: 1 });
        await last.click();
        await expect(splash).toHaveCount(0);
      });
    });
  });
}

test("@webkit issue 2774 — an installed app has no install page", async ({ page }) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, "standalone", { value: true, configurable: true });
  });
  await page.goto("/");
  // Without this wait, "no page" is also true before the app has decided.
  await expect(page.locator(".login-form")).toBeVisible({ timeout: 10_000 });
  await expect(page.locator(".install-splash")).toHaveCount(0);
});
