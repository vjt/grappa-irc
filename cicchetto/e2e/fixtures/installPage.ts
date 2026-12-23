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

export type FakeBrowser = { touchPoints: number; installable: boolean };

/**
 * Before the page loads. With `installable`, the page has an install prompt that
 * waits for `refuseInstall`; without, it has none until `offerInstall`.
 */
export async function pretendBrowser(page: Page, browser: FakeBrowser): Promise<void> {
  await page.addInitScript(({ touchPoints, installable }) => {
    Object.defineProperty(navigator, "maxTouchPoints", { get: () => touchPoints });
    // Chromium may fire its own event: only ours count.
    window.addEventListener(
      "beforeinstallprompt",
      (e) => {
        if (e.isTrusted) e.stopImmediatePropagation();
      },
      true,
    );
    if (!installable) return;
    const userChoice = new Promise((resolve) => {
      window.addEventListener("refuse-install", () => resolve({ outcome: "dismissed" }));
    });
    (window as unknown as { __cicInstallPrompt?: unknown }).__cicInstallPrompt = {
      prompt: () => Promise.resolve(),
      userChoice,
    };
  }, browser);
}

/** The first visit of a fresh context. */
export async function openInstallPage(page: Page, browser: FakeBrowser): Promise<void> {
  await pretendBrowser(page, browser);
  await page.goto("/");
  await expect(page.locator(".install-splash")).toBeVisible();
}

/** The browser offers the installation (again), as Chrome does by itself. */
export const offerInstall = (page: Page): Promise<void> =>
  page.evaluate(() => {
    const userChoice = new Promise((resolve) => {
      window.addEventListener("refuse-install", () => resolve({ outcome: "dismissed" }));
    });
    window.dispatchEvent(
      Object.assign(new Event("beforeinstallprompt", { cancelable: true }), {
        prompt: () => Promise.resolve(),
        userChoice,
      }),
    );
  });

/**
 * The page has its title, its blurb, one thing out of `offers`, and the last
 * button. Anything more, in the page, painted by CSS or laid over it from
 * outside, is an arrow or a "tap here" that came back.
 */
export async function expectNothingElse(page: Page, offers: string[]): Promise<void> {
  const seen = await page.evaluate(() => {
    const splash = document.querySelector(".install-splash");
    const card = document.querySelector(".install-splash-card");
    if (splash === null || card === null) throw new Error("no install page");
    const name = (el: Element) => el.getAttribute("class") ?? el.tagName;
    const inside = [splash, ...splash.querySelectorAll("*")];
    const steps = card.querySelector("ol.install-splash-steps") !== null;
    return {
      page: [...splash.children].map(name),
      card: [...card.children].map(name),
      text: splash.textContent === [...card.children].map((el) => el.textContent).join(""),
      // The three icons of the first step.
      drawings: splash.querySelectorAll("svg").length - (steps ? 3 : 0),
      painted: inside.flatMap((el) =>
        ["::before", "::after"]
          .filter((part) => !["none", "normal"].includes(getComputedStyle(el, part).content))
          .map((part) => name(el) + part),
      ),
      // The page itself is at 200.
      over: [...document.body.querySelectorAll("*")]
        .filter((el) => !splash.contains(el) && Number(getComputedStyle(el).zIndex) >= 200)
        .map(name),
    };
  });
  expect(offers).toContain(seen.card[2]);
  expect(seen).toEqual({
    page: ["install-splash-card"],
    card: ["H1", "install-splash-blurb", seen.card[2], "install-splash-secondary"],
    text: true,
    drawings: 0,
    painted: [],
    over: [],
  });
}

export const refuseInstall = (page: Page): Promise<void> =>
  page.evaluate(() => {
    window.dispatchEvent(new Event("refuse-install"));
  });
