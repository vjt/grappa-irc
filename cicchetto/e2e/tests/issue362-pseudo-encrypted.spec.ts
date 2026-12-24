// Issue 362 — the encrypted chats in the pseudo-language (fixtures/pseudo.ts):
// no text on these screens is written in the code, and a longer language fits.
//
// Both people of a chat, and both browsers of a pairing, speak it, so each
// scene reads the two sides at once. What they write is digits: a plain letter
// on the screen can only be a text of the client.
//
// Not reached here: the answer to a bot's identity check (it needs a bot that
// signs one), an attachment, a message that no device of the peer can read, and
// a request that expires after 24 hours.
//
// Titles with `@webkit` run on the iPhone project, the others on chromium.

import type { Browser, BrowserContextOptions, Page } from "@playwright/test";
import {
  closeMembersDrawer,
  composeSend,
  confirmModal,
  confirmModalCancel,
  confirmModalYes,
  e2eBundleUploaded,
  loginAs,
  openMembersDrawer,
  selectChannel,
  sidebarWindow,
  waitForQueryWindowReady,
} from "../fixtures/cicchettoPage";
import {
  AFTER_A_REASK,
  askToCompare,
  chatLines,
  e2eWindow,
  flipFromRail,
  KEYS_TIMEOUT,
  keyDialog,
  ownKey,
  phase,
  row,
  send,
  trust,
} from "../fixtures/encryptedQuery";
import { fetchE2eDevices, login, type SeededUser, setDisplayPref } from "../fixtures/grappaApi";
import { IrcPeer } from "../fixtures/ircClient";
import { joinFromBanner, offerBanner, openAddDevice, typeCode } from "../fixtures/pairing";
import { expectFits, expectPseudoTexts, SPOKEN, speakPseudo } from "../fixtures/pseudo";
import { AUTOJOIN_CHANNELS, NETWORK_SLUG } from "../fixtures/seedData";
import { provisionPeerSubject, teardownSpecSubject } from "../fixtures/specSubject";
import { expect, specNick, specUser, test } from "../fixtures/test";

const CHANNEL = AUTOJOIN_CHANNELS[0] as string;
const DIALOG = '[data-testid="confirm-modal"]';
const PANE = '[data-testid="e2e-pane"]';
const RAIL = '[data-testid="e2e-rail"]';
const NO_NAMES = ".no-such-element";
const slow = expect.configure({ timeout: KEYS_TIMEOUT });

/** On a wide screen this banner lies over the list of the windows, on a phone over the ☰. */
const closeWorkerBanner = (page: Page): Promise<void> =>
  page.locator('.error-banner[data-source="sw-registration"] .error-banner-dismiss').click();

/** An account that chose the pseudo-language, on the shell, its key bundle on grappa. */
async function open(page: Page, user: SeededUser): Promise<void> {
  await setDisplayPref(user.token, "language", SPOKEN);
  await setDisplayPref(user.token, "show_bottom_bar", true);
  await speakPseudo(page);
  const uploaded = e2eBundleUploaded(page, NETWORK_SLUG);
  await loginAs(page, user);
  await closeWorkerBanner(page);
  await uploaded;
}

/** The encrypted query with `nick`; the shared `equery` waits for an English placeholder. */
async function openEncrypted(page: Page, ownNick: string, nick: string): Promise<void> {
  await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick });
  await composeSend(page, `/equery ${nick}`);
  await expect(page.getByTestId("e2e-pane")).toBeVisible();
}

for (const { tag, width } of [
  { tag: "", width: 1280 },
  { tag: "", width: 393 },
  { tag: "", width: 320 },
  { tag: "@webkit ", width: 393 },
  { tag: "@webkit ", width: 320 },
]) {
  const phone = width < 1000;
  // The worker would answer for the Italian chunk after a reload, with real Italian.
  const context: BrowserContextOptions = {
    viewport: { width, height: 800 },
    hasTouch: phone,
    serviceWorkers: "block",
  };

  test.describe(`${tag}issue 362 — the pseudo-language in the encrypted chats, ${width} px`, () => {
    test.use(context);
    test.setTimeout(180_000);

    const otherPage = async (browser: Browser): Promise<Page> =>
      (await browser.newContext(context)).newPage();

    /** `then` with the rail in view: on a phone it is a drawer. */
    const inRail = async (page: Page, then: () => Promise<void>): Promise<void> => {
      if (phone) await openMembersDrawer(page);
      await then();
      if (phone && (await page.locator(".shell-members.open").count()) > 0) {
        await closeMembersDrawer(page);
      }
    };

    /** `root` is all in the pseudo-language and fits; `more` are the values of this scene. */
    const reads = async (
      page: Page,
      root: string,
      more: string[],
      names = NO_NAMES,
    ): Promise<void> => {
      // The day and the hour of a date are the browser's, in real Italian.
      const day = await page.evaluate(
        (language) =>
          new Intl.DateTimeFormat(language, {
            weekday: "long",
            month: "long",
            day: "numeric",
          }).format(),
        SPOKEN,
      );
      await expectPseudoTexts(page, root, {
        names,
        values: [NETWORK_SLUG, CHANNEL, specNick(), "AM", "PM", day, ...more],
      });
      // The badge of the top bar ends in an ellipsis where the bar is narrow, in
      // English too (issue 2511). The title of its button says it whole.
      await expectFits(page, root, `${names}, .e2e-trust`);
    };

    test("asking for an encrypted chat, and the refusal", async ({ page, browser }, testInfo) => {
      const bob = await provisionPeerSubject(testInfo, "bob");
      const other = await otherPage(browser);
      try {
        await Promise.all([open(page, specUser()), open(other, bob.user)]);
        await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
        await composeSend(page, `/query ${bob.nick}`);
        await waitForQueryWindowReady(page, NETWORK_SLUG, bob.nick);
        await inRail(page, async () => {
          await reads(page, '[data-testid="rail-start-encrypted-chat"]', []);
          await page.getByTestId("rail-start-encrypted-chat").click();
          await expect(confirmModal(page)).toBeVisible();
          await reads(page, DIALOG, [bob.nick]);
          await confirmModalYes(page);
          await expect(confirmModal(page)).toHaveCount(0);
        });
        const card = page.getByTestId("e2e-request-card");
        await slow(card).toHaveAttribute("data-state", "pending");
        await reads(page, '[data-testid="e2e-request-card"]', [bob.nick]);

        await slow(sidebarWindow(other, NETWORK_SLUG, specNick())).toHaveCount(1);
        await selectChannel(other, NETWORK_SLUG, specNick(), { awaitWsReady: false });
        await slow(other.getByTestId("e2e-request-banner")).toBeVisible();
        await reads(other, '[data-testid="e2e-request-banner"]', []);
        await other.getByTestId("e2e-request-reject").click();

        await slow(card).toHaveAttribute("data-state", "refused");
        await reads(page, '[data-testid="e2e-request-card"]', [bob.nick]);
      } finally {
        await other.context().close();
        await teardownSpecSubject(bob);
      }
    });

    test("a chat: a message not sent, the key, the emoji, the search, the ciphertext, the deletion", async ({
      page,
      browser,
    }, testInfo) => {
      const alice = specNick();
      const bob = await provisionPeerSubject(testInfo, "bob");
      const other = await otherPage(browser);
      // On the network and mute, so a message to it waits for keys.
      const mute = await IrcPeer.connect({ nick: `m-${testInfo.testId.slice(-6)}` });
      try {
        await Promise.all([open(page, specUser()), open(other, bob.user)]);

        const step = page.getByTestId("e2e-step");
        const state = page.getByTestId("e2e-row-state");
        await openEncrypted(page, alice, mute.nick);
        await slow(step).toHaveAttribute("data-step", "no-key");
        await send(page, "1 2 3");
        await expect(state).toHaveAttribute("data-state", "queued");
        await reads(page, PANE, [mute.nick]);

        const nobody = `n-${testInfo.testId.slice(-6)}`;
        await openEncrypted(page, alice, nobody);
        await slow(step).toHaveAttribute("data-step", "no-key");
        await send(page, "1 2 3");
        await slow(state).toHaveAttribute("data-state", "failed");
        // On a phone the server's answer lies over the pane, in its own words, and
        // stays there in the next window: read around its lines, then put it away.
        await reads(page, PANE, [nobody], '[data-testid="server-peek"] .scrollback-line');
        if (phone) await page.locator(".server-peek-close").click();

        await openEncrypted(page, alice, bob.nick);
        await openEncrypted(other, bob.nick, alice);
        await send(page, "11 12");
        await slow(row(other, "in", "11 12")).toHaveCount(1);
        await send(other, "21 22");
        await slow(row(page, "in", "21 22")).toHaveCount(1);
        const keys = [await ownKey(page), await ownKey(other)];
        const dids = (await fetchE2eDevices(specUser().token, NETWORK_SLUG)).map((d) => d.did);
        const values = [bob.nick, ...keys, ...dids];
        await reads(page, PANE, values);
        await inRail(page, () => reads(page, RAIL, values));

        await trust(page).click();
        await expect(keyDialog(page)).toBeVisible();
        await reads(page, '[data-testid="e2e-key-dialog"]', values);
        await page.getByTestId("e2e-key-close").click();

        const sas = '[data-testid="e2e-sas"]';
        await askToCompare(page);
        await phase(page, "waiting", KEYS_TIMEOUT);
        await reads(page, sas, values);
        await phase(other, "asked", AFTER_A_REASK);
        await reads(other, sas, values);
        await other.getByTestId("e2e-sas-accept").click();
        await phase(page, "compare", KEYS_TIMEOUT);
        await phase(other, "compare", KEYS_TIMEOUT);
        await reads(page, sas, values);
        await reads(other, sas, values);
        await page.getByTestId("e2e-sas-match").click();
        await phase(page, "confirmed", KEYS_TIMEOUT);
        await reads(page, sas, values);
        await other.getByTestId("e2e-sas-match").click();
        await slow(trust(page)).toHaveAttribute("data-trust", "verified");
        await inRail(page, async () => {
          await expect(page.getByTestId("e2e-rail-comparison")).toBeVisible();
          await reads(page, RAIL, values);
        });
        await trust(page).click();
        await expect(keyDialog(page)).toBeVisible();
        await reads(page, '[data-testid="e2e-key-dialog"]', values);
        await page.getByTestId("e2e-key-close").click();

        await page.getByTestId("e2e-search-toggle").click();
        await reads(page, PANE, values);
        await page.getByTestId("e2e-search-input").fill("21");
        await expect(chatLines(page)).toHaveCount(1);
        await reads(page, PANE, values);
        await page.getByTestId("e2e-search-toggle").click();

        await inRail(page, () => flipFromRail(page, "ciphertext"));
        await expect(chatLines(page).first()).toContainText("E2E ");
        await reads(page, PANE, values, ".scrollback-body");
        if (!phone) {
          const own = sidebarWindow(page, NETWORK_SLUG, e2eWindow(bob.nick));
          await own.locator(".sidebar-window-btn").click({ button: "right" });
          await expect(page.locator(".context-menu")).toBeVisible();
          await reads(page, ".context-menu", values);
          await page.keyboard.press("Escape");
          await own.locator(".sidebar-close").click();
          await expect(confirmModal(page)).toBeVisible();
          await reads(page, DIALOG, values);
          await confirmModalCancel(page);
        }

        await page.getByTestId("e2e-delete-chat").click();
        await expect(confirmModal(page)).toBeVisible();
        await reads(page, DIALOG, values);
        await confirmModalYes(page);
        await expect(sidebarWindow(page, NETWORK_SLUG, e2eWindow(bob.nick))).toHaveCount(0);
      } finally {
        await mute.disconnect("0").catch(() => {});
        await other.context().close();
        await teardownSpecSubject(bob);
      }
    });

    test("an identity held elsewhere, the new one, and the alarm of the peer", async ({
      page,
      browser,
    }, testInfo) => {
      const alice = specNick();
      const bob = await provisionPeerSubject(testInfo, "bob");
      const other = await otherPage(browser);
      try {
        await Promise.all([open(page, specUser()), open(other, bob.user)]);
        await openEncrypted(page, alice, bob.nick);
        await openEncrypted(other, bob.nick, alice);
        await send(page, "11 12");
        await slow(row(other, "in", "11 12")).toHaveCount(1);
        const keys = [await ownKey(page), await ownKey(other)];

        await other.evaluate(() => window.__cic_e2eResetForTests?.());
        await other.reload();
        await closeWorkerBanner(other);
        await openEncrypted(other, bob.nick, alice);
        await slow(other.getByTestId("e2e-identity-elsewhere")).toBeVisible();
        await slow(other.getByTestId("e2e-identity-devices")).toBeVisible();
        await other.getByTestId("e2e-identity-other-way").click();
        await reads(other, PANE, [bob.nick, ...keys]);
        await inRail(other, () => reads(other, RAIL, [bob.nick, ...keys]));
        const uploaded = e2eBundleUploaded(other, NETWORK_SLUG);
        const replace = other.getByTestId("e2e-identity-replace");
        await replace.click();
        await expect(replace).toHaveClass(/confirming/);
        await reads(other, PANE, [bob.nick, ...keys]);
        await replace.click();
        await uploaded;
        await expect(other.getByTestId("e2e-identity-elsewhere")).toHaveCount(0);

        const values = [bob.nick, ...keys, await ownKey(other)];
        for (const { did } of await fetchE2eDevices(specUser().token, NETWORK_SLUG)) {
          values.push(did);
        }
        await send(other, "31 32");
        await slow(page.getByTestId("e2e-step")).toHaveAttribute("data-step", "alarm");
        await reads(page, PANE, values);
        await inRail(page, async () => {
          await expect(page.getByTestId("e2e-rail-alarm-key")).toBeVisible();
          await reads(page, RAIL, values);
        });
        await page.getByTestId("e2e-alarm-accept").click();
        await expect(trust(page)).toHaveAttribute("data-trust", "unverified");
      } finally {
        await other.context().close();
        await teardownSpecSubject(bob);
      }
    });

    test("the pairing of a second browser, with a wrong code and with the right one", async ({
      page,
      browser,
    }) => {
      const user = specUser();
      const other = await otherPage(browser);
      const PANEL = '[data-testid="add-device-panel"]';
      try {
        await open(page, user);
        await openEncrypted(page, specNick(), "n-0");
        // Logs in second: the first browser is the one that starts the identity.
        await speakPseudo(other);
        const second = await login(user.identifier, user.password);
        await loginAs(other, {
          ...user,
          token: second.token,
          subjectJson: JSON.stringify(second.subject),
        });
        await closeWorkerBanner(other);

        if (phone) await openMembersDrawer(page);
        await openAddDevice(page);
        await reads(page, PANEL, []);
        await slow(offerBanner(other)).toBeVisible();
        await reads(other, '.error-banner[data-source="pairing-offer"]', []);
        await page.getByTestId("add-device-close").click();
        await slow(offerBanner(other)).toHaveCount(0);

        const code = await joinFromBanner(page, other);
        await slow(page.getByTestId("pair-code-input")).toBeVisible();
        await reads(page, PANEL, []);
        await reads(other, ".pair-join", []);
        await typeCode(page, String((Number(code) + 1) % 100).padStart(2, "0"));
        await slow(page.getByTestId("code-mismatch")).toBeVisible();
        await reads(page, PANEL, []);
        await slow(other.getByTestId("pair-ended")).toBeVisible();
        await reads(other, ".pair-join", []);
        await page.getByTestId("add-device-close").click();
        await other.locator('.pair-join a[href="/"]').click();
        await closeWorkerBanner(other);

        await typeCode(page, await joinFromBanner(page, other));
        await slow(other.getByTestId("pair-confirm")).toBeVisible();
        await reads(other, ".pair-join", []);
        await reads(page, PANEL, []);
        await other.getByTestId("pair-confirm").click();
        await slow(other.getByTestId("pair-done")).toBeVisible();
        await reads(other, ".pair-join", []);
        await slow(page.getByTestId(`pair-result-${NETWORK_SLUG}`)).toBeVisible();
        await reads(page, PANEL, []);

        await page.getByTestId("add-device-close").click();
        await slow(page.getByTestId("e2e-own-device")).toHaveCount(2);
        const dids = (await fetchE2eDevices(user.token, NETWORK_SLUG)).map((d) => d.did);
        await reads(page, RAIL, ["n-0", await ownKey(page), ...dids]);
        await page.getByTestId("e2e-own-device-revoke").click();
        await expect(confirmModal(page)).toBeVisible();
        await reads(page, DIALOG, dids);
      } finally {
        await other.context().close();
      }
    });
  });
}
