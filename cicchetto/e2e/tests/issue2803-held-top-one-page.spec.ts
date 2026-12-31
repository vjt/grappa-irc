// issue 2803 — one arrival at the top of the scrollback asks for ONE older page.
//
// On iOS a `scrollTop` written while a finger moves the pane does not hold: the
// next touch move puts the finger's own position back. The restore after a
// prepend was lost that way, the pane was still at the top, and it asked for the
// next page, and the next. So the page now waits for the pane to be at rest.
//
// 🔴 THE LOST WRITE IS FAKED HERE. Neither Playwright engine has a native touch
// scroller: no finger that owns the position, no momentum. This file plays that
// part itself, with a synthetic `touchstart`, a `scrollTop` forced back to 0 on
// every frame, and a `touchend`. It proves what the pane does when its write is
// lost. That iOS loses the write, and in which gestures, was measured on real
// simulators; the numbers are in DESIGN_NOTES, entry #2803.
//
// The touch events are plain `Event`s carrying the touch lists: WebKit's
// `TouchEvent` constructor is not reliable.

import type { Page } from "@playwright/test";
import { loginAs, scrollbackLines, selectChannel } from "../fixtures/cicchettoPage";
import { fetchAllMessagesAsc, setReadCursorToId } from "../fixtures/grappaApi";
import { AUTOJOIN_CHANNELS, NETWORK_SLUG } from "../fixtures/seedData";
import { expect, specNick, specUser, test } from "../fixtures/test";

const CHANNEL = AUTOJOIN_CHANNELS[0];

// REST default page size (Grappa.Web.MessagesController.@default_limit).
const REST_PAGE_SIZE = 50;

// Sub-pixel layout and line-box rounding, as in issue1094's spec.
const ANCHOR_TOLERANCE_PX = 12;

// A finger lands on the pane and holds it at the top until `liftFinger`.
async function holdAtTop(page: Page): Promise<void> {
  await page.evaluate(() => {
    const el = document.querySelector<HTMLElement>('[data-testid="scrollback"]');
    if (!el) throw new Error("scrollback container not found");
    const touch = (type: string): void => {
      const e = new Event(type, { bubbles: true, cancelable: true });
      const finger = { identifier: 1, target: el, clientX: 100, clientY: 200 };
      const onScreen = type === "touchend" ? [] : [finger];
      Object.defineProperty(e, "touches", { value: onScreen });
      Object.defineProperty(e, "targetTouches", { value: onScreen });
      Object.defineProperty(e, "changedTouches", { value: [finger] });
      el.dispatchEvent(e);
    };
    let held = true;
    const frame = (): void => {
      if (!held) return;
      if (el.scrollTop !== 0) el.scrollTop = 0;
      requestAnimationFrame(frame);
    };
    touch("touchstart");
    frame();
    Object.assign(window, {
      liftFinger: () => {
        held = false;
        touch("touchend");
      },
    });
  });
}

async function liftFinger(page: Page): Promise<void> {
  await page.evaluate(() => (window as unknown as { liftFinger: () => void }).liftFinger());
}

// The first row fully inside the pane, and its distance from the pane's top.
async function topRow(page: Page): Promise<{ id: string; offset: number }> {
  return await page.evaluate(() => {
    const el = document.querySelector('[data-testid="scrollback"]');
    if (!el) throw new Error("scrollback container not found");
    const paneTop = el.getBoundingClientRect().top;
    for (const row of el.querySelectorAll<HTMLElement>(".scrollback-line[data-msg-id]")) {
      const offset = row.getBoundingClientRect().top - paneTop;
      if (offset >= 0 && row.dataset.msgId) return { id: row.dataset.msgId, offset };
    }
    throw new Error("no fully visible scrollback row");
  });
}

async function rowOffset(page: Page, id: string): Promise<number> {
  return await page.evaluate((msgId) => {
    const el = document.querySelector('[data-testid="scrollback"]');
    const row = el?.querySelector(`.scrollback-line[data-msg-id="${msgId}"]`);
    if (!el || !row) throw new Error(`row ${msgId} left the DOM`);
    return row.getBoundingClientRect().top - el.getBoundingClientRect().top;
  }, id);
}

test("@webkit @touch issue 2803 — a finger holding the pane at the top gets one older page, once it lifts", async ({
  page,
}) => {
  const vjt = specUser();
  // Cursor at the tail: the window opens on its ~50 newest rows (cp14-b2).
  const seeded = await fetchAllMessagesAsc(vjt.token, NETWORK_SLUG, CHANNEL);
  const tail = seeded[seeded.length - 1];
  if (!tail) throw new Error("seeded corpus is empty");
  await setReadCursorToId(vjt.token, NETWORK_SLUG, CHANNEL, tail.id);

  await loginAs(page, vjt);
  await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
  await expect
    .poll(async () => await scrollbackLines(page).count(), { timeout: 10_000 })
    .toBeGreaterThanOrEqual(REST_PAGE_SIZE);
  const initialCount = await scrollbackLines(page).count();
  // More than two pages must be left, or a loop could not show itself.
  expect(seeded.length - initialCount).toBeGreaterThan(2 * REST_PAGE_SIZE);

  let pagesAsked = 0;
  page.on("request", (r) => {
    if (/\/messages\?.*before=/.test(r.url())) pagesAsked += 1;
  });
  const firstPage = page.waitForResponse((r) => /\/messages\?.*before=/.test(r.url()));

  await holdAtTop(page);
  await firstPage;
  // The page is here and the finger still down. Room for the loop to run: each
  // of its turns is one local round trip.
  await page.waitForTimeout(1_500);
  expect(pagesAsked).toBe(1);
  await expect(page.getByTestId("scrollback-loading-older")).toBeVisible();
  const anchor = await topRow(page);

  await liftFinger(page);
  await expect
    .poll(async () => await scrollbackLines(page).count(), { timeout: 10_000 })
    .toBeGreaterThan(initialCount);
  await expect(page.getByTestId("scrollback-loading-older")).toBeHidden();
  expect(Math.abs((await rowOffset(page, anchor.id)) - anchor.offset)).toBeLessThanOrEqual(
    ANCHOR_TOLERANCE_PX,
  );
  expect(pagesAsked).toBe(1);
});
