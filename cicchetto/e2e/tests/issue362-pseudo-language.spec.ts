// Issue 362 — the language of the page, in the browser.
//
//   1. An Italian browser still gets English: Italian is not complete, and a
//      half-translated page is worse than an English one.
//   2. A stored "it" gives the page in Italian. The module that holds the texts
//      waits for its chunk at the top level, so this is also the check that
//      WebKit runs such a page at all (a real iPhone is a separate check).
//   3. The pseudo-language: no text on the screens already translated is
//      written in the code, and a longer language fits. Each screen that is
//      translated later adds itself here.
//
// Not reached here: the banner of a session cut for flooding (it needs the
// server to cut one), and the reason of a failed passkey, whose words belong to
// a slice still to come.
//
// Titles with `@webkit` run on the iPhone project, the others on chromium.

import { expect, type Page, test } from "@playwright/test";
import {
  adminFactValue,
  adminLogin,
  adminSessionRowKey,
  closeMembersDrawer,
  composeTextarea,
  confirmModalCancel,
  confirmModalYes,
  loginAs,
  openAdminSessionDetail,
  openAdminSessionsTab,
  openRailMenu,
  selectChannel,
} from "../fixtures/cicchettoPage";
import { box, meet } from "../fixtures/cornerFloats";
import { answerFetchInPage, type FetchAnswer } from "../fixtures/fetchInPage";
import { setDisplayPref } from "../fixtures/grappaApi";
import {
  ANDROID_UA,
  IPHONE_UA,
  MAC_UA,
  openInstallPage,
  refuseInstall,
} from "../fixtures/installPage";
import {
  expectAllPseudo,
  expectPseudoTexts,
  expectPseudoUnder,
  speakPseudo,
} from "../fixtures/pseudo";
import {
  AUTOJOIN_CHANNELS,
  getSeededAdmin,
  getSeededVjt,
  NETWORK_SLUG,
} from "../fixtures/seedData";
import { specNick, specUser } from "../fixtures/specSubject";
import { test as subjectTest } from "../fixtures/test";

// `BOOT_FETCH_TIMEOUT_MS` in `src/lib/bootTimeout.ts`, which the runner has not.
const BOOT_FETCH_TIMEOUT_MS = 8_000;
const ITALIAN_CHUNK = /\/assets\/it-[\w-]+\.js$/;
const BRAND = ".login-brand";
const FORM = ".login-form";
const SPLASH = ".install-splash-card";

const openLogin = async (page: Page): Promise<void> => {
  await page.addInitScript(() => localStorage.setItem("cic.installChoice", "browser"));
  await page.goto("/login");
  await expect(page.locator("#login-identifier")).toBeVisible();
};
// Not `page.route`: on WebKit it sees nothing once the service worker has the
// page, and the login then reaches the real server.
const answerLogin = (page: Page, answer: () => FetchAnswer | Promise<FetchAnswer>) =>
  answerFetchInPage(page, { url: /\/auth\/login$/, method: "POST" }, answer);
const neverAnswerLogin = (page: Page) => answerLogin(page, () => new Promise(() => {}));
const json = (status: number, body: unknown): FetchAnswer => ({
  status,
  headers: { "content-type": "application/json" },
  body: JSON.stringify(body),
});
const submit = (page: Page) => page.locator(`${FORM} button[type=submit]`).click();

for (const tag of ["", "@webkit "]) {
  test.describe(`${tag}issue 362 — the language of the page`, () => {
    test.describe("with an Italian browser", () => {
      test.use({ locale: "it-IT" });

      test("nothing stored gives English", async ({ page }) => {
        await openLogin(page);
        expect(await page.evaluate(() => navigator.language)).toBe("it-IT");
        await expect(page.getByRole("button", { name: "Connect", exact: true })).toBeVisible();
        await expect(page.locator("html")).toHaveAttribute("lang", "en");
      });
    });

    test("a stored language gives its texts, constants included", async ({ page }) => {
      await page.addInitScript(() => localStorage.setItem("cicchetto.language", "it"));
      await neverAnswerLogin(page);
      await openLogin(page);
      await expect(page.locator("html")).toHaveAttribute("lang", "it");
      await expect(page.getByRole("button", { name: "Connetti", exact: true })).toBeVisible();
      await page.locator("#login-identifier").fill("alice");
      await submit(page);
      await expect(page.getByTestId("login-connecting")).toContainText("connessione a IRC…");
    });
  });

  test(`${tag}issue 362 — a language that never arrives gives the page in English`, async ({
    page,
  }) => {
    await page.addInitScript(() => {
      localStorage.setItem("cic.installChoice", "browser");
      localStorage.setItem("cicchetto.language", "it");
    });
    const asked = page.waitForRequest(ITALIAN_CHUNK);
    await page.route(ITALIAN_CHUNK, () => {}); // never answered
    await page.goto("/login", { waitUntil: "commit" });
    await asked;
    // The page waits as long as any request of its start: that long, and a margin.
    await expect(page.getByRole("button", { name: "Connect", exact: true })).toBeVisible({
      timeout: BOOT_FETCH_TIMEOUT_MS + 5_000,
    });
    await expect(page.locator("html")).toHaveAttribute("lang", "en");
  });

  test.describe(`${tag}issue 362 — the pseudo-language`, () => {
    test.beforeEach(({ page }) => speakPseudo(page));

    test("login: the form, Advanced and the recovery code", async ({ page }) => {
      await openLogin(page);
      await expectAllPseudo(page, FORM, BRAND);
      await page.locator(".login-advanced-toggle").click();
      await expect(page.getByTestId("login-incognito-hint")).toBeVisible();
      await expectAllPseudo(page, FORM, BRAND);
      await page.locator(".login-alt-auth").last().click();
      await expect(page.locator("#login-recovery-code")).toBeVisible();
      await expectAllPseudo(page, FORM, BRAND);
    });

    test("login: the errors that the form finds by itself", async ({ page }) => {
      await openLogin(page);
      const error = page.locator(".login-error");
      const shows = async (act: () => Promise<void>, before: string | null) => {
        await act();
        if (before === null) await expect(error).toBeVisible();
        else await expect(error).not.toHaveText(before);
        await expectAllPseudo(page, FORM, BRAND);
        return error.innerText();
      };
      const nick = page.locator("#login-identifier");
      await nick.fill("1alice");
      let last = await shows(() => submit(page), null);
      await nick.fill("alice@nowhere");
      last = await shows(() => submit(page), last);
      await page.locator(".login-advanced-toggle").click();
      last = await shows(() => page.locator(".login-alt-auth").first().click(), last);
      await nick.fill("alice");
      await page.locator(".login-alt-auth").last().click();
      await shows(() => page.locator(`.login-advanced .login-connect`).click(), last);
    });

    test("login: a captcha that does not load", async ({ page }) => {
      await answerLogin(page, () =>
        json(400, { error: "captcha_required", provider: "turnstile", site_key: "x" }),
      );
      // Turnstile's script, which the worker hides from `page.route` too. The
      // page's own policy refuses a `data:` script, so its load fails for real.
      await page.addInitScript(() => {
        const src = Object.getOwnPropertyDescriptor(HTMLScriptElement.prototype, "src");
        Object.defineProperty(HTMLScriptElement.prototype, "src", {
          ...src,
          set(url: string) {
            const turnstile = url.startsWith("https://challenges.cloudflare.com/");
            src?.set?.call(this, turnstile ? "data:," : url);
          },
        });
      });
      await openLogin(page);
      await page.locator("#login-identifier").fill("alice");
      await submit(page);
      await expect(page.locator(".login-error")).toBeVisible();
      await expectAllPseudo(page, FORM, BRAND);
    });

    test("login: the connecting messages", async ({ page }) => {
      await neverAnswerLogin(page);
      await openLogin(page);
      await page.locator("#login-identifier").fill("alice");
      await submit(page);
      const message = page.locator(".login-connecting-msg");
      await expect(message).toBeVisible();
      await expectAllPseudo(page, ".login-connecting", BRAND);
      const first = await message.innerText();
      await expect(message).not.toHaveText(first);
      await expectAllPseudo(page, ".login-connecting", BRAND);
    });

    test("login: the second factor", async ({ page }) => {
      await answerLogin(page, () => json(200, { two_factor_required: true, challenge_token: "x" }));
      await openLogin(page);
      await page.locator("#login-identifier").fill("alice");
      await submit(page);
      await expect(page.getByTestId("totp-login-form")).toBeVisible();
      await expectAllPseudo(page, FORM, BRAND);
    });
  });
}

for (const tag of ["", "@webkit "]) {
  test.describe(`${tag}issue 362 — the pseudo-language on the install page`, () => {
    test.beforeEach(({ page }) => speakPseudo(page));

    // The narrowest phone: what fits there fits everywhere.
    const viewport = { width: 320, height: 568 };

    test.describe("a desktop browser that cannot install", () => {
      test.use({ userAgent: MAC_UA, viewport });
      test("the hint", async ({ page }) => {
        await openInstallPage(page, { touchPoints: 0, installable: false });
        await expect(page.locator(".install-splash-hint")).toBeVisible();
        await expectAllPseudo(page, SPLASH, BRAND);
      });
    });

    test.describe("Android", () => {
      test.use({ userAgent: ANDROID_UA, viewport });
      test("the button, before and during the installation, and the lines", async ({ page }) => {
        await openInstallPage(page, { touchPoints: 5, installable: true });
        const install = page.locator(".install-splash-primary");
        await expect(install).toBeEnabled();
        await expectAllPseudo(page, SPLASH, BRAND);
        const before = await install.innerText();
        await install.click();
        await expect(install).not.toHaveText(before);
        await expectAllPseudo(page, SPLASH, BRAND);
        await refuseInstall(page);
        await expect(page.getByTestId("install-android-lines")).toBeVisible();
        await expectAllPseudo(page, SPLASH, BRAND);
      });
    });

    test.describe("an iPhone", () => {
      test.use({ userAgent: IPHONE_UA, viewport });
      test("the steps", async ({ page }) => {
        await openInstallPage(page, { touchPoints: 5, installable: false });
        await expect(page.getByTestId("install-ios-steps")).toBeVisible();
        await expectAllPseudo(page, SPLASH, BRAND);
      });
    });
  });
}

// The page around them is still English (slice 14), so not `expectAllPseudo`:
// only the two values, an age and a size, which come from the modules that every
// screen shares.
for (const tag of ["", "@webkit "]) {
  test(`${tag}issue 362 — the pseudo-language in an age and a size of the admin pages`, async ({
    page,
  }) => {
    await speakPseudo(page);
    await adminLogin(page, getSeededAdmin());
    // The account itself has no language, so the page announces that it changed
    // elsewhere. On a phone that banner lies over the ☰, like every other one.
    const banner = page.locator('.error-banner[data-source="language-changed"]');
    await banner.locator(".error-banner-dismiss").click();
    await expect(banner).toHaveCount(0);
    await openAdminSessionsTab(page);
    const { id } = JSON.parse(getSeededVjt().subjectJson) as { id: string };
    const key = await adminSessionRowKey(page, "user", id);

    const age = page.getByTestId(`admin-session-last-seen-${key}`);
    await expect(age).toHaveText(/^\[\d+[^\sa-zA-Z\d]~+\]$/);
    expect(await age.evaluate((el) => el.scrollWidth - el.clientWidth)).toBeLessThanOrEqual(0);

    const memory = await adminFactValue(await openAdminSessionDetail(page, key), "memory");
    expect(memory).toMatch(/^\d+ \[[^\sa-zA-Z\d]{2}~+\]$/);
  });
}

// The shell: home, the list of the windows, the rail and the message box. Other
// slices still have English beside them, so each scene reads its own part only.
const CHANNEL = AUTOJOIN_CHANNELS[0] as string;
const DIALOG = '[data-testid="confirm-modal"]';

/** The shell in the pseudo-language, on an account that chose it: no banner says that it changed. */
async function openShell(page: Page, { windowBar }: { windowBar: boolean }): Promise<void> {
  const { token } = specUser();
  await setDisplayPref(token, "language", "it");
  await setDisplayPref(token, "show_bottom_bar", windowBar);
  await speakPseudo(page);
  await loginAs(page, specUser(), { noSidebarNetworks: !windowBar });
  await expect(page.locator(".home-pane-registered")).toBeVisible();
}

const known = () => [NETWORK_SLUG, CHANNEL, specNick()];
const expectShellPseudo = (page: Page, root: string, names: string) =>
  expectPseudoUnder(page, root, { names, values: known() });

const NO_NAMES = ".no-such-element";
const HOME_SAME = [
  ".home-pane-network-reason", // a word of the server
  ".home-pane-available-connect", // "+" and the name of a network
  // Slice 8: the welcome, the featured channels, the shared session.
  ".home-pane-welcome p",
  ".home-pane-networks-section .home-pane-section-intro",
  ".home-pane-featured-heading",
  ".home-pane-featured",
  ".home-pane-share",
].join(", ");
// Slice 9.
const CANCEL = '[data-testid="confirm-modal-cancel"]';

for (const tag of ["", "@webkit "]) {
  for (const width of [320, 393]) {
    subjectTest.describe(`${tag}issue 362 — the pseudo-language in the shell, ${width} px`, () => {
      subjectTest.use({ viewport: { width, height: 660 }, hasTouch: true });

      subjectTest("home, connected and not, and its dialogs", async ({ page }) => {
        await openShell(page, { windowBar: true });
        const home = () => expectShellPseudo(page, ".home-pane", HOME_SAME);
        const disconnect = page.locator(".home-pane-network-disconnect");
        await expect(disconnect).toBeVisible();
        await home();
        const title = await page.locator(".home-pane-welcome .home-pane-title").evaluate((el) => {
          const text = document.createRange();
          text.selectNodeContents(el);
          const { x, y, width, height } = text.getBoundingClientRect();
          return { x, y, width, height };
        });
        const opener = await box(page.getByTestId("shell-chrome-rail-opener"));
        expect(meet(title, opener), "the title runs under the ☰").toBe(false);

        await disconnect.click();
        await expectShellPseudo(page, DIALOG, CANCEL);
        await confirmModalYes(page);
        const remove = page.locator(".home-pane-network-remove");
        await expect(remove).toBeVisible();
        await home();
        await remove.click();
        await expectShellPseudo(page, DIALOG, CANCEL);
        await confirmModalCancel(page);
      });

      subjectTest("the rail, on home and on a channel", async ({ page }) => {
        await openShell(page, { windowBar: true });
        await openRailMenu(page);
        await expectShellPseudo(page, ".rail-actions", NO_NAMES);
        await closeMembersDrawer(page);
        await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
        await openRailMenu(page);
        await expect(page.getByTestId("rail-mute-picker")).toBeVisible();
        await expectShellPseudo(page, ".rail-actions", NO_NAMES);
      });

      subjectTest("the message box", async ({ page }) => {
        await openShell(page, { windowBar: true });
        await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
        await expectPseudoTexts(page, ".bottom-bar", { names: NO_NAMES, values: known() });
        await expectShellPseudo(page, ".compose-box", NO_NAMES);
        const message = composeTextarea(page);
        await message.fill("a long line ".repeat(60));
        await expect(page.locator(".compose-box-warning")).toBeVisible();
        await expectShellPseudo(page, ".compose-box-warning", NO_NAMES);
        await message.fill("/");
        await expect(page.getByTestId("command-menu")).toBeVisible();
        await expectShellPseudo(page, ".command-menu", ".command-menu-entry");
        await message.fill("/away lunch");
        await message.press("Enter");
        await expect(page.locator(".compose-box-notice")).toBeVisible();
        await expectShellPseudo(page, ".compose-box-notice", NO_NAMES);
      });
    });
  }

  // Not at 320 px: a pane that narrow keeps the window bar (issue 2161).
  subjectTest.describe(`${tag}issue 362 — the pseudo-language in the shell, 393 px`, () => {
    subjectTest.use({ viewport: { width: 393, height: 660 }, hasTouch: true });

    subjectTest("the list of the windows, away and not", async ({ page }) => {
      await openShell(page, { windowBar: false });
      const list = page.locator(".shell-sidebar");
      const openList = async () => {
        await page.locator(".topic-bar-windows-opener").click();
        await expect(list).toBeInViewport({ ratio: 1 });
      };
      await openList();
      const channel = list.locator(`li[data-window-name="${CHANNEL}"]`);
      await expect(channel).toBeVisible();
      const modes = await list.locator(".sidebar-umode-indicator").innerText();
      const expectList = () =>
        expectPseudoUnder(page, ".shell-sidebar", {
          names: NO_NAMES,
          values: [...known(), modes],
        });
      await expectList();

      await channel.locator(".sidebar-window-btn").click();
      await expect(list).toHaveCount(0); // its way out is over
      const message = composeTextarea(page);
      await message.fill("/away lunch");
      await message.press("Enter");
      await expect(page.locator(".compose-box-notice")).toBeVisible();
      await openList();
      await expect(list.locator(".sidebar-away-badge")).toBeVisible();
      await expectList();
    });
  });
}
