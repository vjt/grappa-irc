// issue 2803 — where the scrollback is, and moving it. The one place in the
// e2e tree that does either.
//
// The pane is `column-reverse`: the browser counts `scrollTop` from the newest
// row, 0 there and negative above. A spec means one of two distances instead,
// from the oldest row or from the newest, and both are read here off the boxes
// of the pane and of its rows. So they are right whichever way the browser
// counts, and also while rows that came in hang under the end of the pane. A
// move is a difference, which has the same sign in both directions.

import type { Locator, Page } from "@playwright/test";

export type ScrollbackGeometry = {
  /** Px of content hidden above the pane; 0 at the oldest row. */
  readonly fromTop: number;
  /** Px of content hidden below the pane; 0 at the newest row. */
  readonly fromTail: number;
  readonly scrollHeight: number;
  readonly clientHeight: number;
};

export type ScrollbackTarget = { readonly fromTop: number } | { readonly fromTail: number };

/**
 * Runs IN the page: it may name nothing outside itself. Both distances are the
 * raw floats, never below 0: every caller compares with a threshold of its own.
 */
export const paneInPage = (el: Element, to: ScrollbackTarget | null): ScrollbackGeometry => {
  const read = (): ScrollbackGeometry => {
    const rows = el.querySelector(":scope > .scrollback-rows");
    if (rows === null) throw new Error("scrollbackPane: the pane has no .scrollback-rows");
    const style = getComputedStyle(el);
    const content = rows.getBoundingClientRect();
    const top = el.getBoundingClientRect().top + el.clientTop;
    const above = top - (content.top - Number.parseFloat(style.paddingTop));
    const below = content.bottom + Number.parseFloat(style.paddingBottom) - (top + el.clientHeight);
    return {
      fromTop: Math.max(0, above),
      fromTail: Math.max(0, below),
      scrollHeight: el.scrollHeight,
      clientHeight: el.clientHeight,
    };
  };
  if (to !== null) {
    const now = read();
    el.scrollTop += "fromTop" in to ? to.fromTop - now.fromTop : now.fromTail - to.fromTail;
    el.dispatchEvent(new Event("scroll"));
  }
  return read();
};

export const scrollbackPane = (page: Page): Locator => page.locator('[data-testid="scrollback"]');

export async function scrollbackGeometry(page: Page): Promise<ScrollbackGeometry> {
  return await scrollbackPane(page).evaluate(paneInPage, null);
}

/** A move with no gesture behind it. Resolves with where the pane is then. */
export async function moveScrollback(
  page: Page,
  to: ScrollbackTarget,
): Promise<ScrollbackGeometry> {
  return await scrollbackPane(page).evaluate(paneInPage, to);
}

/** To halfway between the oldest row and the newest. */
export async function moveScrollbackToMiddle(page: Page): Promise<ScrollbackGeometry> {
  const { scrollHeight, clientHeight } = await scrollbackGeometry(page);
  return await moveScrollback(page, { fromTop: Math.floor((scrollHeight - clientHeight) / 2) });
}

type PaneWindow = { __paneInPage: typeof paneInPage };

/** For a recorder that runs in the page: the reader, as `window.__paneInPage`. */
export const PANE_IN_PAGE = `window.__paneInPage = ${paneInPage.toString()};`;
export type { PaneWindow };
