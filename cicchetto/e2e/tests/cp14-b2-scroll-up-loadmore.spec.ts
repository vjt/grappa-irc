// CP14 B2 — scroll-up triggers loadMore on the focused channel.
//
// Production bug: server has 200 rows for #spec-wN, cic loads latest 50,
// user scrolls to top, NOTHING happens — the older 150 rows are never
// fetched. Root cause: `ScrollbackPane.tsx` `onScroll` only updates
// the `atBottom` signal, never calls `loadMore` (which exists at
// `lib/scrollback.ts` and works fine in isolation, see scrollback.test.ts).
//
// Fix landed alongside this spec:
//   - `lib/scrollback.ts`: in-flight Set + exhausted Set; `loadMore`
//     gates on both. (Concurrency guard long-deferred from S22 review C5.)
//   - `ScrollbackPane.tsx`: extend `onScroll` to call `loadMore` when
//     `scrollTop ≤ 200px`, capture scroll-position before the await,
//     restore as `newScrollHeight - oldScrollHeight + oldScrollTop`
//     after merge so the user's view doesn't yank.
//
// Runs on the 200-row corpus the #1078 fixture seeds into this spec's own
// subject at provision time (`specSubject.ts:SEED_COUNT`, itself mirroring
// the seeder sidecar's `--count 200`). Same tiny-viewport (800×300) trick
// as B1 so the latest REST page reliably overflows and "is the scrollback
// longer than the viewport" is measurable.

import type { Page } from "@playwright/test";
import { loginAs, scrollbackLines, selectChannel } from "../fixtures/cicchettoPage";
import { fetchAllMessagesAsc, setReadCursorToId } from "../fixtures/grappaApi";
import { scrollbackGeometry } from "../fixtures/scrollbackPane";
import { AUTOJOIN_CHANNELS, NETWORK_SLUG } from "../fixtures/seedData";
import { expect, specNick, specUser, test } from "../fixtures/test";

const CHANNEL = AUTOJOIN_CHANNELS[0];

// REST default page size (Grappa.Web.MessagesController.@default_limit).
const REST_PAGE_SIZE = 50;

// Mirror of ScrollbackPane.LOAD_MORE_THRESHOLD_PX. Re-declared here
// because the const isn't exported; if it changes, both sides need to
// update — test stays in lockstep with the production threshold.
const LOAD_MORE_THRESHOLD_PX = 200;

// Scroll the scrollback to the top with a REAL wheel gesture (mirrors
// cursor-forward-only.spec.ts::scrollByPx / issue168 helpers).
//
// A synthetic `el.scrollTop = 0; dispatchEvent(new Event("scroll"))`
// fires `onScroll` (so loadMore DOES trigger — it's called
// unconditionally there) but NEVER fires `onWheel`, so
// `lastInputEventAtMs` is never stamped. That leaves the #168
// `markerActivationPending` latch armed: when the loadMore prepend
// recreates the ref-keyed <For> rows, the length-effect re-asserts
// "marker-or-tail" (or the stale-`lastScrollTop` atBottom race keeps
// atBottom=true) and SNAPS the pane to the tail — the flake
// (distanceFromBottom≈7). A real WheelEvent stamps
// `lastInputEventAtMs` → clears the latch → the length-effect falls
// through to the atBottom=false preserve path, and the wheel is a
// genuine monotonic scroll DECREASE so atBottom flips false
// deterministically. One big wheel-up clamps scrollTop to 0, well
// within LOAD_MORE_THRESHOLD_PX, so onScroll owns loadMore with the
// correct post-scroll geometry.
async function wheelScrollbackToTop(page: Page): Promise<void> {
  const box = await page.locator('[data-testid="scrollback"]').boundingBox();
  if (!box) throw new Error("scrollback bounding box null");
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.wheel(0, -100_000);
}

test.describe("CP14 B2 — scroll-up triggers loadMore (no end-of-history bounce)", () => {
  test.use({ viewport: { width: 800, height: 300 } });

  test("scroll-to-top fetches older rows and preserves user's scroll position", async ({
    page,
  }) => {
    const vjt = specUser();

    // Plant the read cursor at the tail BEFORE login, so the channel
    // hydrates through the cursor-PRESENT arm: `after(cursor)` returns
    // nothing (all read) and the pane opens on the ~50-row read-context
    // page — "cic loads latest 50", which is the state this spec is about.
    //
    // Without it the subject has no read position, cic takes the cold-buffer
    // recovery arm (`?after=0&limit=200`, observed in the #1078 CI trace)
    // and the pane opens holding the channel's OLDEST rows. Scroll-up then
    // has nothing older to fetch, whatever the corpus depth: `loadMore`
    // pages backwards from the oldest LOADED id, and that arm already
    // loaded the oldest row in the channel. A deeper seed does not fix it —
    // the read position does.
    //
    // Note this is not a prop: an operator who scrolls up has read the
    // channel. The old shared subject got the same state for free, from a
    // `restoreReadCursorToTail` in a fixture that #1078 deleted.
    const seeded = await fetchAllMessagesAsc(vjt.token, NETWORK_SLUG, CHANNEL);
    const tail = seeded[seeded.length - 1];
    if (!tail) throw new Error("cp14-b2: seeded #spec-wN corpus is empty");
    await setReadCursorToId(vjt.token, NETWORK_SLUG, CHANNEL, tail.id);

    await loginAs(page, vjt);
    await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });

    // Wait for initial REST page (≥50 rows + the auto-joined own-nick
    // JOIN line that selectChannel waits for already).
    await expect
      .poll(async () => await scrollbackLines(page).count(), { timeout: 10_000 })
      .toBeGreaterThanOrEqual(REST_PAGE_SIZE);

    const initialCount = await scrollbackLines(page).count();

    // Guard the precondition, or the assertion below tests nothing: if the
    // pane already holds the whole corpus there is no older page for
    // scroll-up to fetch, and a green run would only mean "loadMore was
    // never needed". This is exactly how the spec failed under #1078 —
    // loudly here, instead of as a mystery timeout 20 lines down.
    expect(initialCount).toBeLessThan(seeded.length);
    const g0 = await scrollbackGeometry(page);
    expect(g0.scrollHeight).toBeGreaterThan(g0.clientHeight);

    // Scroll to the top — well within LOAD_MORE_THRESHOLD_PX.
    await wheelScrollbackToTop(page);

    // The fetch is async; poll for the row count to grow past the
    // initial REST page. With 200 seeded rows and PAGE_SIZE=50, one
    // loadMore should land an additional 50 (rows 101..150).
    await expect
      .poll(async () => await scrollbackLines(page).count(), { timeout: 10_000 })
      .toBeGreaterThan(initialCount);

    // After the merge the reader still looks at the same rows — NOT bounced
    // to the bottom (the bug this pins). They were at the oldest row, so what
    // is above them now is the height of the page that came in.
    const g1 = await scrollbackGeometry(page);
    expect(g1.fromTop).toBeGreaterThan(0);
    // And nowhere near the bottom — we did NOT auto-scroll-to-tail.
    expect(g1.fromTail).toBeGreaterThan(LOAD_MORE_THRESHOLD_PX);
  });

  test("repeated scroll-up loads progressively older rows until exhausted", async ({ page }) => {
    const vjt = specUser();
    await loginAs(page, vjt);
    await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });

    await expect
      .poll(async () => await scrollbackLines(page).count(), { timeout: 10_000 })
      .toBeGreaterThanOrEqual(REST_PAGE_SIZE);

    // 200 seeded rows + auto-join JOIN line. Initial REST page = 50.
    // Drain the corpus by repeatedly scrolling-to-top and waiting for
    // strict growth. `toBeGreaterThan(prev)` (strict) is the key —
    // `toBeGreaterThanOrEqual` resolves immediately and races the
    // async loadMore round-trip, breaking the loop early. Cap rounds
    // at 10 so a regression that breaks loadMore doesn't hang the
    // test until the suite-wide 10-min Playwright kill.
    for (let round = 0; round < 10; round++) {
      const before = await scrollbackLines(page).count();
      if (before >= 200) break;
      await wheelScrollbackToTop(page);
      try {
        await expect
          .poll(async () => await scrollbackLines(page).count(), { timeout: 5_000 })
          .toBeGreaterThan(before);
      } catch {
        // Strict growth timed out — channel exhausted or stuck. Break
        // out and let the final assertion decide whether we made it.
        break;
      }
    }

    const finalCount = await scrollbackLines(page).count();
    expect(finalCount).toBeGreaterThanOrEqual(200);
  });
});
