// Issue 2803 — ten swipes up through the history: nothing but the finger moves
// the line the reader is looking at.
//
// Reported on an iPhone: a swipe reaches the top of what is loaded, the older
// page comes in while the pane still coasts, and the reader is thrown by the
// height of that page. iOS does not keep a scroll position written while a
// finger or a coasting scroll owns the pane, so the pane now counts from its
// newest row and rows above the reader need no write at all.
//
// The gesture is a stand-in, and what it can and cannot tell is this: no engine
// here coasts like iOS, so each frame of a swipe is one move made by the page,
// under a finger the pane is told of and then without it. What is proved is that
// a page that lands at ANY frame of that leaves the line where the last move put
// it. That iOS drops a write is not provable here; that there is no need of one
// is (`writes`).

import type { Page } from "@playwright/test";
import { loginAs, scrollbackLines, selectChannel } from "../fixtures/cicchettoPage";
import { fetchAllMessagesAsc, setReadCursorToId } from "../fixtures/grappaApi";
import { PANE_IN_PAGE, type PaneWindow } from "../fixtures/scrollbackPane";
import { AUTOJOIN_CHANNELS, NETWORK_SLUG } from "../fixtures/seedData";
import { expect, specNick, specUser, test } from "../fixtures/test";

const CHANNEL = AUTOJOIN_CHANNELS[0];

// Mirror of the server's `/messages` default page.
const REST_PAGE_SIZE = 50;

const SWIPES = 10;

// A line may be off by what the engine rounds a position to.
const LINE_TOLERANCE_PX = 1;

type Swiped = {
  /** Px the line moved between two frames in which the gesture did not move it. */
  worst: number;
  /** Positions written by anybody but the gesture. */
  writes: number;
  /** Pages of older rows that came in, by the frame of the swipe they met. */
  underFinger: number;
  coasting: number;
};

async function tenSwipes(page: Page, swipes: number): Promise<Swiped> {
  await page.evaluate(PANE_IN_PAGE);
  return await page.evaluate(async (count) => {
    const { __paneInPage: paneInPage } = window as unknown as PaneWindow;
    const el = document.querySelector<HTMLElement>('[data-testid="scrollback"]');
    if (!el) throw new Error("scrollback container not found");
    const raw = Object.getOwnPropertyDescriptor(Element.prototype, "scrollTop");
    if (!raw?.get || !raw.set) throw new Error("no scrollTop accessor to listen on");
    const { get, set } = raw;
    const seen: Swiped = { worst: 0, writes: 0, underFinger: 0, coasting: 0 };
    Object.defineProperty(el, "scrollTop", {
      configurable: true,
      get: () => get.call(el),
      set: (to: number) => {
        seen.writes += 1;
        set.call(el, to);
      },
    });

    const touch = (type: string): void => {
      const e = new Event(type, { bubbles: true, cancelable: true });
      const finger = { identifier: 1, target: el, clientX: 100, clientY: 200 };
      const onScreen = type === "touchend" ? [] : [finger];
      Object.defineProperty(e, "touches", { value: onScreen });
      Object.defineProperty(e, "targetTouches", { value: onScreen });
      Object.defineProperty(e, "changedTouches", { value: [finger] });
      el.dispatchEvent(e);
    };
    const frame = (): Promise<void> => new Promise((r) => requestAnimationFrame(() => r()));
    const lines = () => el.querySelectorAll<HTMLElement>(".scrollback-line[data-msg-id]");
    const offsetOf = (row: Element): number =>
      row.getBoundingClientRect().top - el.getBoundingClientRect().top;
    const topLine = (): { id: string; offset: number } => {
      for (const row of lines()) {
        const offset = offsetOf(row);
        if (offset >= 0 && row.dataset.msgId) return { id: row.dataset.msgId, offset };
      }
      throw new Error("no fully visible scrollback row");
    };
    const oldest = (): number => Number(lines()[0]?.dataset.msgId);

    let line = topLine();
    let first = oldest();
    // One frame: the line must be where the last move left it, then it moves up
    // by `by`, or by what there is above.
    const step = async (by: number, held: boolean): Promise<void> => {
      await frame();
      const row = el.querySelector(`.scrollback-line[data-msg-id="${line.id}"]`);
      if (!row) throw new Error(`row ${line.id} left the DOM`);
      seen.worst = Math.max(seen.worst, Math.abs(offsetOf(row) - line.offset));
      if (oldest() < first) {
        first = oldest();
        if (held) seen.underFinger += 1;
        else seen.coasting += 1;
      }
      const room = paneInPage(el, null).fromTop;
      if (room > 0) set.call(el, (get.call(el) as number) - Math.min(by, room));
      line = topLine();
    };

    for (let swipe = 0; swipe < count; swipe++) {
      touch("touchstart");
      for (let i = 0; i < 12; i++) await step(40, true);
      touch("touchend");
      for (let by = 40; by > 1; by *= 0.93) await step(by, false);
    }
    Reflect.deleteProperty(el, "scrollTop");
    return seen;
  }, swipes);
}

test("@webkit @touch issue 2803 — ten swipes up: pages come in and the line is the finger's alone", async ({
  page,
}) => {
  const vjt = specUser();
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
  // More than two pages to come, or the swipes prove nothing.
  expect(seeded.length - initialCount).toBeGreaterThan(2 * REST_PAGE_SIZE);

  // A page asked for twice is one the reader pays for twice.
  const asked: string[] = [];
  page.on("request", (r) => {
    const before = /\/messages\?.*before=(\d+)/.exec(r.url())?.[1];
    if (before !== undefined) asked.push(before);
  });

  const seen = await tenSwipes(page, SWIPES);

  const report = JSON.stringify({ ...seen, asked });
  expect(seen.underFinger + seen.coasting, report).toBeGreaterThanOrEqual(2);
  expect(seen.worst, report).toBeLessThanOrEqual(LINE_TOLERANCE_PX);
  expect(seen.writes, report).toBe(0);
  expect(new Set(asked).size, report).toBe(asked.length);
  expect(await scrollbackLines(page).count()).toBeGreaterThan(initialCount + REST_PAGE_SIZE);
});
