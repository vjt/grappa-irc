// Issue 2774 — opening the install page as a given browser. A user agent and a
// count of touch points are all that the page looks at, so this proves the
// branch and the layout, on Playwright's own engines, and not a real phone.
import { expect, type Page } from "@playwright/test";

export const IPHONE_UA =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1";
/** An iPad says this too. Only its touch points tell it from a real Mac. */
export const MAC_UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15";
export const ANDROID_UA =
  "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Mobile Safari/537.36";

/**
 * The first visit of a fresh context. With `installable`, the page has an
 * install prompt that waits for `refuseInstall`; without, it never gets one.
 */
export async function openInstallPage(
  page: Page,
  browser: { touchPoints: number; installable: boolean },
): Promise<void> {
  await page.addInitScript(({ touchPoints, installable }) => {
    Object.defineProperty(navigator, "maxTouchPoints", { get: () => touchPoints });
    // Chromium may fire its own event: only the one below counts.
    window.addEventListener("beforeinstallprompt", (e) => e.stopImmediatePropagation(), true);
    if (!installable) return;
    const userChoice = new Promise((resolve) => {
      window.addEventListener("refuse-install", () => resolve({ outcome: "dismissed" }));
    });
    (window as unknown as { __cicInstallPrompt?: unknown }).__cicInstallPrompt = {
      prompt: () => Promise.resolve(),
      userChoice,
    };
  }, browser);
  await page.goto("/");
  await expect(page.locator(".install-splash")).toBeVisible();
}

export const refuseInstall = (page: Page): Promise<void> =>
  page.evaluate(() => {
    window.dispatchEvent(new Event("refuse-install"));
  });
