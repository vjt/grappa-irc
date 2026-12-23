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
// server to cut one), the reason of a failed passkey, the screen of a start that
// fails, a file that is too large, and in the chat: the lines for IRC operators
// (KILL, WALLOPS, GLOBOPS), a peer that changes host, an encrypted message that
// was lost or is arriving, the bar and the buttons of a long scrollback.
//
// Titles with `@webkit` run on the iPhone project, the others on chromium.

import { expect, type Page, test } from "@playwright/test";
import { DECODABLE_VIDEO, silentMp3, TINY_PNG_HEX } from "../fixtures/bytes";
import {
  adminFactValue,
  adminLogin,
  adminSessionRowKey,
  bootVisitor,
  closeMembersDrawer,
  composeTextarea,
  confirmModalCancel,
  confirmModalYes,
  expectShellReady,
  inviteBanner,
  inviteBannerJoin,
  loginAs,
  openAdminSessionDetail,
  openAdminSessionsTab,
  openMembersDrawer,
  openRailMenu,
  openSettingsDrawer,
  selectChannel,
} from "../fixtures/cicchettoPage";
import { box, meet } from "../fixtures/cornerFloats";
import { answerFetchInPage, type FetchAnswer } from "../fixtures/fetchInPage";
import {
  adminDeleteUploadBySlug,
  createThrowawayUser,
  deleteUserBestEffort,
  fetchAllMessagesAsc,
  GRAPPA_BASE_URL,
  login,
  mintVisitor,
  reapVisitors,
  setDisplayPref,
  setUploadConfirmEnabled,
} from "../fixtures/grappaApi";
import {
  ANDROID_UA,
  IPHONE_UA,
  MAC_UA,
  openInstallPage,
  refuseInstall,
} from "../fixtures/installPage";
import { IrcPeer } from "../fixtures/ircClient";
import {
  expectAllPseudo,
  expectFits,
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
import { recordShares } from "../fixtures/webShare";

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
].join(", ");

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
        await expectShellPseudo(page, DIALOG, NO_NAMES);
        await confirmModalYes(page);
        const remove = page.locator(".home-pane-network-remove");
        await expect(remove).toBeVisible();
        await home();
        await remove.click();
        await expectShellPseudo(page, DIALOG, NO_NAMES);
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

// The chat and the answers of the commands. What people write here is digits,
// so that a plain letter on the screen can only be a text of the client.
// The IRC server holds back a client that sends many commands, for longer than
// the 5 s that `expect` waits.
const eventually = expect.configure({ timeout: 25_000 });
const rand = () => crypto.randomUUID().slice(0, 6);

/** Types in the message box. Not `composeSend`, which finds the button by its English name. */
async function say(page: Page, text: string): Promise<void> {
  const message = composeTextarea(page);
  await message.fill(text);
  await message.press("Enter");
}

/** The shell in `channel`, which `/join` opens. */
async function openChannel(page: Page, channel: string): Promise<void> {
  await openShell(page, { windowBar: true });
  await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
  await say(page, `/join ${channel}`);
  await eventually(page.locator(".topic-bar-channel")).toHaveText(channel);
  await selectChannel(page, NETWORK_SLUG, channel, { ownNick: specNick() });
}

/** The strings in a value from the server. A letter or two could hide a piece of an English word. */
function wordsIn(value: unknown): string[] {
  if (typeof value === "string") return value.length > 2 ? [value] : [];
  return typeof value === "object" && value !== null ? Object.values(value).flatMap(wordsIn) : [];
}

const serverRows = (channel: string) =>
  fetchAllMessagesAsc(specUser().token, NETWORK_SLUG, channel);

/** What the server wrote or passed on in a window: hosts, reasons, the words of a CTCP. */
async function serverWords(channel: string): Promise<string[]> {
  return (await serverRows(channel)).flatMap((row) => wordsIn([row.sender, row.body, row.meta]));
}

for (const { tag, width } of [
  { tag: "", width: 1280 },
  { tag: "", width: 393 },
  { tag: "@webkit ", width: 393 },
]) {
  subjectTest.describe(`${tag}issue 362 — the pseudo-language in the chat, ${width} px`, () => {
    subjectTest.use({ viewport: { width, height: 800 }, hasTouch: width < 1000 });
    subjectTest.setTimeout(120_000);

    const lines = (page: Page, kind: string) =>
      page.locator(`[data-testid="scrollback-line"][data-kind="${kind}"]`);

    subjectTest("a line of every kind, and the menu of a message", async ({ page }) => {
      const channel = `#i362-${rand()}`;
      const peer = await IrcPeer.connect({ nick: `p-${rand()}` });
      // Three people, because the server slows down one who sends too much.
      const talker = await IrcPeer.connect({ nick: `t-${rand()}` });
      const guest = await IrcPeer.connect({ nick: `g-${rand()}` });
      const guestNicks = [guest.nick];
      try {
        talker.answerCtcpPing();
        await peer.join(channel);
        await talker.join(channel);
        await peer.topic(channel, "1 2 3");
        await openChannel(page, channel);
        await eventually(page.getByTestId("topic-join-line")).toBeVisible();

        talker.privmsg(channel, "11 12 13");
        const message = lines(page, "privmsg").filter({ hasText: "11 12 13" });
        await eventually(message).toBeVisible();
        await message.click({ button: "right" });
        await eventually(page.locator(".context-menu")).toBeVisible();
        await expectPseudoUnder(page, ".context-menu", {
          names: NO_NAMES,
          values: ["!addquote"],
        });
        await page.keyboard.press("Escape");
        await eventually(page.locator(".context-menu")).toHaveCount(0);

        talker.action(channel, "21");
        talker.notice(channel, "31");
        await guest.join(channel);
        const renamed = `r-${rand()}`;
        guestNicks.push(renamed);
        await guest.changeNick(renamed);
        await guest.part(channel, "41");
        await guest.join(channel);
        await peer.kick(channel, renamed, "51");
        await peer.mode(channel, "+o", specNick());
        await eventually(lines(page, "mode")).toBeVisible();
        await say(page, "/topic -delete");
        await eventually(lines(page, "topic")).toBeVisible();
        await say(page, "/topic");
        await eventually(page.getByTestId("topic-show-line")).toBeVisible();
        await say(page, `/notice ${talker.nick} 71`);
        await say(page, `/ctcp ${talker.nick} VERSION`);
        await eventually(lines(page, "privmsg").filter({ hasText: "CTCP VERSION" })).toBeVisible();
        await say(page, `/ping ${talker.nick}`);
        // Their notice, ours, and the time of the ping.
        await eventually.poll(() => lines(page, "notice").count()).toBeGreaterThanOrEqual(3);
        await talker.disconnect("61");
        await peer.topic(channel, "81");
        await eventually(lines(page, "topic")).toHaveCount(2);
        for (const kind of ["action", "join", "part", "quit", "nick_change", "kick"]) {
          await eventually(lines(page, kind).first(), kind).toBeVisible();
        }

        await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
        peer.privmsg(channel, "91");
        await eventually
          .poll(async () => (await serverRows(channel)).some((row) => row.body === "91"))
          .toBe(true);
        await selectChannel(page, NETWORK_SLUG, channel, { ownNick: specNick() });
        await eventually(page.getByTestId("unread-marker")).toBeVisible();

        await expectPseudoUnder(page, '[data-testid="scrollback"]', {
          names: ".scrollback-day-separator", // a date: its words are the browser's
          values: [
            ...known(),
            channel,
            peer.nick,
            talker.nick,
            ...guestNicks,
            "+o",
            "CTCP VERSION",
            "CTCP PING",
            ...(await serverWords(channel)),
            ...(await serverWords("$server")),
          ],
        });
      } finally {
        await guest.disconnect("0").catch(() => {});
        await talker.disconnect("0").catch(() => {});
        await peer.disconnect("0").catch(() => {});
      }
    });

    subjectTest("the topic and the members of a channel of your own", async ({ page }) => {
      const channel = `#i362-${rand()}`;
      await openChannel(page, channel);
      const same = { names: NO_NAMES, values: [...known(), channel] };
      const strip = page.getByTestId("topic-strip");
      await eventually(strip).toBeVisible();
      await expectPseudoTexts(page, ".topic-bar", same);

      const edit = page.getByTestId("topic-modal-edit");
      const modal = page.locator(".topic-modal");
      await strip.click();
      await eventually(edit).toBeVisible();
      await expectPseudoUnder(page, ".topic-modal", same);
      await edit.click();
      await eventually(page.getByTestId("topic-modal-editor")).toBeVisible();
      await expectPseudoUnder(page, ".topic-modal", same);
      await page.getByTestId("topic-modal-editor").fill("1 2 3");
      await page.getByTestId("topic-modal-save").click();
      await eventually(modal).toHaveCount(0);
      await eventually(strip).toContainText("1 2 3");
      await strip.click();
      await eventually(page.locator(".topic-modal-meta")).toBeVisible();
      await expectPseudoUnder(page, ".topic-modal", same);
      await page.locator(".topic-modal-close").click();

      if (width < 1000) await openMembersDrawer(page);
      await eventually(page.locator(".members-pane .member-name")).toBeVisible();
      await expectPseudoUnder(page, ".members-pane", same);
    });

    subjectTest("the invitations, sent and received", async ({ page }) => {
      const channel = `#i362-${rand()}`;
      const other = `#i362-${rand()}`;
      const peer = await IrcPeer.connect({ nick: `p-${rand()}` });
      try {
        await openChannel(page, channel);
        await say(page, `/invite ${peer.nick} ${channel}`);
        await peer.join(other);
        peer.rawInvite(specNick(), other);
        const expectRow = async (row: string, window: string) => {
          await eventually(page.locator(row).first()).toBeVisible();
          await expectPseudoUnder(page, row, {
            names: NO_NAMES,
            values: [...known(), channel, other, peer.nick, ...(await serverWords(window))],
          });
        };
        // The line of an invitation is in the channel it invites to.
        await eventually(inviteBanner(page, NETWORK_SLUG, other)).toBeVisible();
        await inviteBannerJoin(page, NETWORK_SLUG, other).click();
        await eventually(page.locator(".topic-bar-channel")).toHaveText(other);
        await expectRow('[data-testid="scrollback-line"]:has(.scrollback-invite-join)', other);
        await selectChannel(page, NETWORK_SLUG, "Server", { awaitWsReady: false });
        await expectRow('[data-testid="invite-ack-row"]', "$server");
        await expectRow('[data-testid="scrollback-line"][data-kind="mode"]', "$server");
      } finally {
        await peer.disconnect("0").catch(() => {});
      }
    });

    subjectTest("the mentions of an absence, and a person who is away", async ({ page }) => {
      const peer = await IrcPeer.connect({ nick: `p-${rand()}` });
      try {
        await openShell(page, { windowBar: true });
        await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
        const same = { names: NO_NAMES, values: [...known(), peer.nick] };
        await peer.join(CHANNEL);
        await say(page, "/away 1");
        await eventually(page.locator(".compose-box-notice")).toBeVisible();
        const mark = `${Date.now()}`;
        peer.privmsg(CHANNEL, `${specNick()} ${mark}`);
        await eventually(lines(page, "privmsg").filter({ hasText: mark })).toBeVisible();
        await say(page, "/away");
        await eventually(page.getByTestId("mentions-row")).toBeVisible();
        await expectPseudoUnder(page, ".mentions-header, .mentions-list", same);
        await page.getByTestId("mentions-close").click();

        await peer.away("2");
        await say(page, `/msg ${peer.nick} 3`);
        await eventually(page.getByTestId("peer-away-banner")).toBeVisible();
        await expectPseudoUnder(page, ".peer-away-banner", same);
      } finally {
        await peer.disconnect("0").catch(() => {});
      }
    });

    subjectTest("the answers of the commands", async ({ page }) => {
      const channel = `#i362-${rand()}`;
      const nobody = `n-${rand()}`;
      await openChannel(page, channel);
      // The commands that an answer names in a hole.
      const same = { names: NO_NAMES, values: [...known(), channel, nobody, "whois", "amsg"] };
      const failed = ".compose-box-error";
      const done = ".compose-box-notice";
      // `shows` is what stays as it is typed: it tells this answer from the one before.
      for (const { command, at, shows } of [
        { command: "/kick", at: failed, shows: "kick" },
        { command: "/zzz", at: failed, shows: "zzz" },
        { command: `/mode ${nobody}`, at: failed, shows: nobody },
        { command: "/query NickServ", at: failed, shows: "NickServ" },
        { command: "/alias zzz whois", at: done, shows: "zzz" },
        { command: `/notify ${nobody}`, at: done, shows: nobody },
        { command: "/amsg 1", at: done, shows: channel },
        {
          command: `/ignore ${nobody} 1*`,
          at: '[data-testid="command-output-line"]',
          shows: nobody,
        },
      ]) {
        await say(page, command);
        await eventually(page.locator(at), command).toContainText(shows);
        await expectPseudoUnder(page, at, { ...same, values: [...same.values, shows] });
      }
    });
  });
}

// The windows of the IRC commands: people, channels, modes and bans.
const CHANNEL_LIST = /\/networks\/[^/]+\/directory(\?|$)/;
// "+m", the name of a mode in every language.
const MODES = [..."abcdefghijklmnopqrstuvwxyz"].flatMap((m) => [`+${m}`, `+${m.toUpperCase()}`]);

/** Fills with what the server says in its answers of these kinds: hosts, servers, the words about a person. */
function serverAnswers(page: Page, kinds: string[]): string[] {
  const words: string[] = [];
  page.on("websocket", (socket) =>
    socket.on("framereceived", ({ payload }) => {
      const answer = JSON.parse(`${payload}`)[4];
      if (kinds.includes(answer?.kind)) words.push(...wordsIn(answer));
    }),
  );
  return words;
}

for (const { tag, width } of [
  { tag: "", width: 1280 },
  { tag: "", width: 393 },
  { tag: "", width: 320 },
  { tag: "@webkit ", width: 393 },
  { tag: "@webkit ", width: 320 },
]) {
  subjectTest.describe(
    `${tag}issue 362 — the pseudo-language in the IRC windows, ${width} px`,
    () => {
      subjectTest.use({ viewport: { width, height: 660 }, hasTouch: width < 1000 });
      subjectTest.setTimeout(120_000);

      subjectTest("the WHOIS card, WHO and the names", async ({ page }) => {
        const answered = serverAnswers(page, ["whois_bundle", "who_reply", "names_reply"]);
        const channel = `#i362-${rand()}`;
        const peer = await IrcPeer.connect({ nick: `p-${rand()}`, gecos: "1 2 3" });
        try {
          await openChannel(page, channel);
          await peer.join(channel);
          await peer.away("4 5 6");
          const expectWindow = (id: string, names: string) =>
            expectPseudoUnder(page, `[data-testid="${id}"]`, {
              names,
              values: [...known(), channel, peer.nick, ...answered],
            });

          await say(page, `/whois ${peer.nick}`);
          await eventually(page.getByTestId("whois-card")).toBeVisible();
          await expectWindow("whois-card", ".whois-card-umodes");
          for (const { command, id } of [
            { command: `/who ${channel}`, id: "who-modal" },
            { command: "/names", id: "names-modal" },
          ]) {
            await say(page, command);
            await eventually(page.getByTestId(id)).toContainText(peer.nick);
            await expectWindow(id, NO_NAMES);
            await page.keyboard.press("Escape");
            await eventually(page.getByTestId(id)).toHaveCount(0);
          }
        } finally {
          await peer.disconnect("0").catch(() => {});
        }
      });

      subjectTest("the list of the channels: old, unknown, and never fetched", async ({ page }) => {
        const row = { topic: "1 2 3", user_count: 1234, featured: true };
        const full = { entries: [CHANNEL, "#1"].map((name) => ({ ...row, name })), total: 1234 };
        const never = { next_cursor: null, captured_at: null };
        let list: object = {};
        await answerFetchInPage(page, { url: CHANNEL_LIST, method: "GET" }, () => json(200, list));
        await openShell(page, { windowBar: true });
        const pane = page.locator(".directory-pane");
        const expectList = async (answer: object, shows: string) => {
          list = answer;
          await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
          await say(page, "/list");
          await eventually(pane.locator(shows)).toBeVisible();
          await expectShellPseudo(page, ".directory-pane", NO_NAMES);
          await pane.locator(".directory-sort-toggle").click();
          await eventually(pane.locator(shows)).toBeVisible();
          await expectShellPseudo(page, ".directory-pane", NO_NAMES);
          await pane.locator(".directory-close").click();
          await eventually(pane).toHaveCount(0);
        };
        const captured_at = new Date(Date.now() - 5 * 86_400_000).toISOString();
        await expectList(
          { ...never, ...full, captured_at, status: "stale" },
          ".directory-row-badge",
        );
        await expectList(
          { ...never, entries: [], total: 0, status: "unknown" },
          ".directory-empty",
        );
        await expectList({ ...never, ...full, status: "stale" }, ".directory-stale");
      });

      subjectTest("the modes, of a channel and of the user", async ({ page }) => {
        const channel = `#i362-${rand()}`;
        await openChannel(page, channel);
        const expectModes = async (command: string, id: string, shows: string) => {
          const window = page.getByTestId(id);
          await say(page, command);
          await eventually(window.locator(shows).first()).toBeVisible();
          await expectPseudoUnder(page, `[data-testid="${id}"]`, {
            names: ".mode-modal-toggle-flag",
            values: [...known(), channel, ...MODES],
          });
          await page.keyboard.press("Escape");
          await eventually(window).toHaveCount(0);
        };
        await expectModes("/mode", "mode-modal", ".mode-modal-param-input");
        await expectModes("/umode", "umode-modal", ".mode-modal-toggle-param");
        // No longer an operator: the title says so too.
        await say(page, `/mode ${channel} -o ${specNick()}`);
        await expectModes("/mode", "mode-modal", ".mode-modal-readonly");
      });

      subjectTest("the ban list, empty and not, as an operator and not", async ({ page }) => {
        const answered = serverAnswers(page, ["banlist_bundle"]); // who set a ban
        const channel = `#i362-${rand()}`;
        await openChannel(page, channel);
        const window = page.getByTestId("banlist-modal");
        const mask = "1*!*@*";
        const expectBans = () =>
          expectPseudoUnder(page, '[data-testid="banlist-modal"]', {
            names: "option", // the forms of a mask
            values: [...known(), channel, mask, ...answered],
          });
        await say(page, "/banlist");
        // Empty first: a ban added while the list is on its way would be lost (issue 386).
        await eventually(window.locator(".banlist-modal-empty")).toContainText(channel);
        await expectBans();
        await page.getByTestId("banlist-add-input").fill(mask);
        await page.getByTestId("banlist-add-btn").click();
        await eventually(window.locator(".banlist-modal-mask")).toHaveText(mask);
        await expectBans();
        await page.keyboard.press("Escape");
        await eventually(window).toHaveCount(0);

        await say(page, `/mode ${channel} -o ${specNick()}`);
        await say(page, "/banlist");
        await eventually(window.locator(".banlist-modal-hint")).toBeVisible();
        await eventually(window.locator(".banlist-modal-mask")).toHaveText(mask);
        await expectBans();
      });
    },
  );
}

// The errors and the banners. The messages of the errors that a browser cannot
// cause are in the unit tests.
const SEND = /\/channels\/[^/]+\/messages(\?|$)/;
const JOIN = /\/networks\/[^/]+\/channels(\?|$)/;

for (const { tag, width } of [
  { tag: "", width: 1280 },
  { tag: "", width: 393 },
  { tag: "", width: 320 },
  { tag: "@webkit ", width: 393 },
  { tag: "@webkit ", width: 320 },
]) {
  subjectTest.describe(`${tag}issue 362 — the pseudo-language in the errors, ${width} px`, () => {
    // Without a service worker its own banner shows for real, and no first
    // activation reloads the page under the others.
    subjectTest.use({
      viewport: { width, height: 660 },
      hasTouch: width < 1000,
      serviceWorkers: "block",
    });
    subjectTest.setTimeout(120_000);

    const banner = (page: Page, source: string) =>
      page.locator(`.error-banner[data-source="${source}"]`);

    subjectTest("the banners, and a join that the server refuses", async ({ page }) => {
      const channel = `#i362-${rand()}`;
      const peer = await IrcPeer.connect({ nick: `p-${rand()}` });
      try {
        await answerFetchInPage(page, { url: JOIN, method: "POST" }, () =>
          json(404, { error: "not_found" }),
        );
        await openShell(page, { windowBar: true });
        await eventually(banner(page, "sw-registration")).toBeVisible();
        await peer.join(channel);
        peer.rawInvite(specNick(), channel);
        await eventually(inviteBanner(page, NETWORK_SLUG, channel)).toBeVisible();

        await page.waitForFunction(
          () =>
            window.__cic_socketHealth?.state().state === "open" &&
            window.__cic_bundleHash?.serverHash() != null,
        );
        // The browser's words for the worker, and the two versions of the app.
        const words = await page.evaluate(() => {
          window.__cic_bundleHash?.setServerHash("1234567");
          for (let i = 0; i < 5; i++) window.__cic_socketHealth?.recordError();
          const { name, message } = window.__cic_swRegistration?.state().error ?? {};
          const hash = window.__cic_bundleHash?.bootHash()?.slice(0, 7);
          return [name, message, hash].filter((word) => word !== undefined);
        });
        const expectBanners = () =>
          expectPseudoUnder(page, ".error-banners", {
            names: NO_NAMES,
            values: [...known(), channel, peer.nick, ...words],
          });
        await expect(banner(page, "bundle-refresh")).toBeVisible();
        await expect(banner(page, "ws")).toBeVisible();
        await expectBanners();
        await page.evaluate(() =>
          window.__cic_socketHealth?.recordClose({ code: 1011, reason: "1 2 3" }),
        );
        await expect(banner(page, "ws")).toContainText("1 2 3");
        await expectBanners();
        await page.evaluate(() => window.dispatchEvent(new Event("offline")));
        await expect(banner(page, "connectivity")).toBeVisible();
        await expectBanners();
        await page.evaluate(() => window.dispatchEvent(new Event("online")));
        await expect(banner(page, "connectivity")).toHaveCount(0);

        await inviteBannerJoin(page, NETWORK_SLUG, channel).click();
        await expect(page.locator(".toast-error")).toBeVisible();
        await expectPseudoUnder(page, ".toast-stack", {
          names: NO_NAMES,
          values: [...known(), channel],
        });
      } finally {
        await peer.disconnect("0").catch(() => {});
      }
    });

    subjectTest("a message that the server refuses", async ({ page }) => {
      let refusal = json(429, { error: "rate_limited" });
      await answerFetchInPage(page, { url: SEND, method: "POST" }, () => refusal);
      await openShell(page, { windowBar: true });
      // On a wide screen the banner lies over the list of the windows.
      await banner(page, "sw-registration").locator(".error-banner-dismiss").click();
      await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
      const error = page.locator(".compose-box-error");
      await say(page, "1");
      await expect(error).toBeVisible();
      await expectShellPseudo(page, ".compose-box-error", NO_NAMES);
      const before = await error.innerText();
      refusal = json(413, { error: "too_large" });
      await say(page, "2");
      await expect(error).not.toHaveText(before);
      await expectShellPseudo(page, ".compose-box-error", NO_NAMES);
    });
  });
}

// Registration, recovery, sharing and quitting; then uploads, the viewer, the
// radio and the credits.
const NETWORKS = /\/networks$/;

/** Pushes events to the page on the user's topic, as the server does. */
async function serverEvents(page: Page): Promise<(event: object) => void> {
  let push = (_event: object): void => {
    throw new Error("the page has not joined the user's topic");
  };
  await page.routeWebSocket(/\/socket\/websocket/, (socket) => {
    const server = socket.connectToServer();
    socket.onMessage((message) => {
      const [joinRef, , topic, event] = JSON.parse(`${message}`);
      if (event === "phx_join" && /^grappa:user:[^/]+$/.test(topic)) {
        push = (payload) => socket.send(JSON.stringify([joinRef, null, topic, "event", payload]));
      }
      server.send(message);
    });
  });
  return (event) => push(event);
}

async function pasteLines(page: Page, count: number): Promise<void> {
  await composeTextarea(page).evaluate((el, text) => {
    const clipboardData = new DataTransfer();
    clipboardData.setData("text/plain", text);
    el.dispatchEvent(
      new ClipboardEvent("paste", { clipboardData, bubbles: true, cancelable: true }),
    );
  }, Array(count).fill("1").join("\n"));
}

for (const { tag, width } of [
  { tag: "", width: 1280 },
  { tag: "", width: 393 },
  { tag: "", width: 320 },
  { tag: "@webkit ", width: 393 },
  { tag: "@webkit ", width: 320 },
]) {
  const place = `${tag}issue 362 — the pseudo-language in`;

  subjectTest.describe(`${place} the account and its session, ${width} px`, () => {
    subjectTest.use({ viewport: { width, height: 660 }, hasTouch: width < 1000 });
    subjectTest.setTimeout(120_000);

    subjectTest("the registration of a nick, and the recovery of one", async ({ page }) => {
      const real = await fetch(`${GRAPPA_BASE_URL}/networks`, {
        headers: { authorization: `Bearer ${specUser().token}` },
      });
      const networks = ((await real.json()) as { id: number; slug: string }[]).map((network) => ({
        ...network,
        services_flavor: "azzurra",
      }));
      await answerFetchInPage(page, { url: NETWORKS, method: "GET" }, () => json(200, networks));
      await answerFetchInPage(page, { url: SEND, method: "POST" }, () => json(202, {}));
      const push = await serverEvents(page);
      await openShell(page, { windowBar: true });

      await page.getByTestId(`home-register-nick-${NETWORK_SLUG}`).click();
      const wizard = page.getByTestId("registration-wizard");
      const error = page.getByTestId("registration-wizard-error");
      const next = page.getByTestId("registration-wizard-next");
      const expectStep = async (step: number) => {
        await expect(wizard).toHaveAttribute("data-step", `${step}`);
        await expectShellPseudo(page, ".registration-wizard", NO_NAMES);
      };
      await expectStep(1);
      await next.click();
      for (const { step, field, value } of [
        { step: 2, field: "email", value: "1@example.com" },
        { step: 3, field: "password", value: "12345678" },
        { step: 5, field: "code", value: "123" },
      ]) {
        // Empty first: the wizard says what it wants.
        await next.click();
        await expect(error).toBeVisible();
        await expectStep(step);
        await page.getByTestId(`registration-wizard-${field}`).fill(value);
        await next.click();
        if (step !== 3) continue;
        await expectStep(4);
        await eventually(page.getByTestId("registration-wizard-timeout")).toBeVisible();
        await expectStep(4);
        await next.click();
      }
      await eventually(page.getByTestId("registration-wizard-timeout")).toBeVisible();
      await expectStep(6);
      const network_id = networks.find(({ slug }) => slug === NETWORK_SLUG)?.id;
      push({ kind: "session_identity_changed", network_id, identified: true, account: null });
      await expect(page.getByTestId("registration-wizard-success")).toBeVisible();
      await expectStep(6);
      await expect(wizard).toHaveCount(0); // it closes by itself

      const network = NETWORK_SLUG;
      const expectRecovery = () => expectShellPseudo(page, ".recover-modal", NO_NAMES);
      for (const step of ["identify", "register", "nick", "recover", "release"]) {
        push({ kind: "recover_progress", network, step, status: "running", reason: null });
      }
      await expect(page.getByTestId("recover-modal-step")).toHaveCount(5);
      await expectRecovery();
      const failure = page.getByTestId("recover-modal-failure");
      let before = "";
      for (const reason of ["wrong_password", "nick_unavailable", "services_declined", null]) {
        push({ kind: "recover_result", network, outcome: "failed", reason });
        await expect(failure).toBeVisible();
        await expect(failure).not.toHaveText(before);
        await expectRecovery();
        before = await failure.innerText();
      }
      push({ kind: "recover_result", network, outcome: "succeeded", reason: null });
      await expect(page.getByTestId("recover-modal-success")).toBeVisible();
      await expectRecovery();
    });

    subjectTest("the home of a guest, and the session to share", async ({ page }) => {
      const visitor = await mintVisitor(`v-${rand()}`);
      try {
        await setDisplayPref(visitor.token, "language", "it");
        await speakPseudo(page);
        await recordShares(page); // a browser that can share has one button more
        await bootVisitor(page, visitor);
        const share = page.getByTestId("home-share-session");
        await expect(share).toBeVisible();
        const same = { names: HOME_SAME, values: [visitor.network_slug, visitor.nick] };
        await expectPseudoUnder(page, ".home-pane", same);
        await share.click();
        await expect(page.getByTestId("share-countdown")).toBeVisible();
        await expect(page.getByTestId("share-native")).toBeVisible();
        await expectPseudoTexts(page, ".share-modal", same);
        // Not the header itself: its × reaches into the padding of the window on purpose.
        await expectFits(page, ".share-modal-header h2, .share-modal > :not(header)", NO_NAMES);
      } finally {
        await reapVisitors(getSeededAdmin().token, visitor.id);
      }
    });

    subjectTest("a shared link that carries nothing", async ({ page }) => {
      await speakPseudo(page);
      await page.goto("/share");
      await expect(page.getByTestId("share-consume-error")).toBeVisible();
      await expectAllPseudo(page, ".share-consume", BRAND);
    });

    subjectTest("the end of an account", async ({ page }) => {
      const admin = getSeededAdmin();
      const name = `e2e362-${rand()}`;
      const id = await createThrowawayUser(admin.token, name, "test-password-not-secret");
      try {
        const { token, subject } = await login(`${name}@grappa.test`, "test-password-not-secret");
        await setDisplayPref(token, "language", "it");
        await speakPseudo(page);
        await page.addInitScript(
          ([bearer, who]) => {
            localStorage.setItem("grappa-token", bearer);
            localStorage.setItem("grappa-subject", who);
            localStorage.setItem("cic.installChoice", "browser");
          },
          [token, JSON.stringify(subject)] as const,
        );
        await page.goto("/");
        await expectShellReady(page);
        await openSettingsDrawer(page);
        await page.getByTestId("delete-account-btn").click();
        await expect(page.getByTestId("delete-account-modal")).toBeVisible();
        await expectPseudoUnder(page, ".delete-account-modal", { names: NO_NAMES, values: [name] });
      } finally {
        await deleteUserBestEffort(admin.token, id);
      }
    });
  });

  subjectTest.describe(`${place} the files, the radio and the credits, ${width} px`, () => {
    subjectTest.use({ viewport: { width, height: 660 }, hasTouch: width < 1000 });
    subjectTest.setTimeout(120_000);

    subjectTest("an upload that works, one that fails, and the viewer", async ({ page }) => {
      const channel = `#i362-${rand()}`;
      const png = Buffer.from(TINY_PNG_HEX, "hex");
      const files = [
        { name: "1.png", mimeType: "image/png", buffer: png },
        // More than the viewer shows.
        { name: "2.txt", mimeType: "text/plain", buffer: Buffer.alloc(600 * 1024, "1 2 3\n") },
        { name: "3.png", mimeType: "image/png", buffer: png },
      ];
      const preview = [
        ...files,
        { ...DECODABLE_VIDEO, name: "4.webm" },
        { name: "5.pdf", mimeType: "application/pdf", buffer: Buffer.from("%PDF-1.4\n") },
      ];
      const values = [...known(), channel, ...preview.map(({ name }) => name)];
      const picker = page.locator("input[data-file-picker]");
      await setUploadConfirmEnabled(specUser().token, true);
      await recordShares(page);
      await openChannel(page, channel);
      await page.evaluate(() =>
        localStorage.setItem("image-upload-privacy-acknowledged:embedded", "1"),
      );

      await picker.setInputFiles(preview);
      await expect(page.getByTestId("confirm-modal-attachment")).toHaveCount(preview.length);
      await expect(page.getByTestId("confirm-modal-attachment-source")).toBeVisible();
      // How long the server keeps a file is a list of slice 5, still in English.
      await expectPseudoUnder(page, DIALOG, { names: "option", values });
      await confirmModalCancel(page);

      await picker.setInputFiles({ name: "6.zip", mimeType: "application/zip", buffer: png });
      await confirmModalYes(page);
      const failed = page.locator(".compose-box-upload-error-msg");
      await expect(failed).toBeVisible();
      // The types it takes, "jpg, png, …", are names.
      const types = (await failed.innerText()).match(/\w+(, \w+)+/)?.[0] ?? "";
      await expectPseudoUnder(page, ".compose-box-upload-error", {
        names: NO_NAMES,
        values: [types, "6.zip"],
      });

      await picker.setInputFiles(files);
      await expect(page.getByTestId("confirm-modal-attachment")).toHaveCount(files.length);
      await confirmModalYes(page);
      const links = page.locator('[data-testid="scrollback"] .scrollback-link');
      await eventually(links).toHaveCount(files.length);
      const urls = await links.evaluateAll((all) => all.map((a) => (a as HTMLAnchorElement).href));
      const gone = urls[2]?.match(/\/uploads\/([a-z2-7]{26})/)?.[1];
      if (gone === undefined) throw new Error(`no upload in ${urls[2]}`);
      await adminDeleteUploadBySlug(getSeededAdmin().token, gone);

      const viewer = page.locator(".media-viewer-modal");
      const expectViewer = async (nth: number, shows: string) => {
        await links.nth(nth).click();
        await expect(viewer.locator(shows).first()).toBeVisible();
        await expectPseudoUnder(page, ".media-viewer-modal", {
          names: NO_NAMES,
          values: [...values, ...urls],
        });
      };
      const close = async () => {
        await viewer.locator(".media-viewer-close").click();
        await expect(viewer).toHaveCount(0);
      };
      await expectViewer(0, "img.media-viewer-media");
      await close();
      await expectViewer(1, ".media-viewer-text-truncated");
      await close();
      await expectViewer(2, ".media-viewer-error");
    });

    subjectTest("a paste of many lines, and of too many", async ({ page }) => {
      await openShell(page, { windowBar: true });
      await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
      for (const lines of [4, 1_000]) {
        await pasteLines(page, lines);
        await expect(page.locator(DIALOG)).toBeVisible();
        await expectShellPseudo(page, DIALOG, NO_NAMES);
        await confirmModalCancel(page);
        await expect(page.locator(DIALOG)).toHaveCount(0);
      }
    });

    subjectTest("the radio, and what /np answers", async ({ page }) => {
      await page.route("https://ice.somafm.com/**", (route) =>
        route.fulfill({ contentType: "audio/mpeg", body: silentMp3(8) }),
      );
      await answerFetchInPage(page, { url: /^https:\/\/api\.somafm\.com\//, method: null }, () =>
        json(503, {}),
      );
      await openShell(page, { windowBar: true });
      await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
      const station = "Groove Salad";
      const error = page.locator(".compose-box-error");
      const expectAnswer = async () => {
        await say(page, "/np");
        await expect(error).toBeVisible();
        await expectPseudoUnder(page, ".compose-box-error", {
          names: NO_NAMES,
          values: [...known(), "/np", station],
        });
      };
      await expectAnswer();
      const nothingPlays = await error.innerText();

      await openRailMenu(page);
      await page.getByTestId("rail-action-radio").click();
      await page.getByTestId("rail-radio-station-groovesalad").click();
      await expect(page.getByTestId("audio-mini-player")).toBeVisible();
      await expect(page.getByTestId("rail-radio-now")).toBeVisible();
      await expectPseudoUnder(page, ".rail-radio", {
        // What a station says of itself.
        names: [
          ".rail-radio-station-title",
          ".rail-radio-station-genres",
          ".rail-radio-station-format",
          ".rail-radio-now-genres",
        ].join(", "),
        values: [
          station,
          ...(await page
            .locator(".rail-radio-station")
            .evaluateAll((all) => all.map((row) => row.getAttribute("title") ?? ""))),
        ],
      });
      await expectPseudoUnder(page, ".audio-mini-player", {
        names: ".audio-mini-player-label", // the station
        values: [],
      });
      await page.getByTestId("rail-radio-picker-close").click();
      if (width < 1000) await closeMembersDrawer(page);
      await expectAnswer();
      await expect(error).not.toHaveText(nothingPlays);
    });

    subjectTest("the window of the credits", async ({ page }) => {
      await openShell(page, { windowBar: true });
      await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
      await say(page, "/credits");
      await expect(page.getByTestId("credits-modal")).toBeVisible();
      // The roll moves and the bar has only icons, so only the texts. The prose is English in every language.
      await expectPseudoTexts(page, ".credits-modal", {
        names: [
          ".credits-movement",
          ".credits-title",
          ".credits-version",
          ".credits-build",
          ".credits-person",
          ".credits-cow",
          ".credits-thanks",
          ".credits-finale-line",
          ".credits-manifesto",
          ".credits-prose",
        ].join(", "),
        values: [],
      });
    });
  });
}
