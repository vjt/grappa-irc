import { untrack } from "solid-js";
import type { ChannelKey } from "./channelKey";

// issue 2803 — where the reader is, for the one question the store has about
// it: which end of a full window is further from them, and goes. The store
// says WHEN it needs to know, the pane reads WHAT is on screen, so the store
// stays free of the DOM and an ordinary arrival costs no layout read.
//
// The answer is the id of a row on the reader's screen, or null when nobody is
// up in that window: no pane, another window, or a pane following the tail.
type ReaderRow = (key: ChannelKey) => number | null;

let current: ReaderRow | null = null;

/** One pane answers at a time. Returns what takes the answer back. */
export const setReaderRow = (fn: ReaderRow): (() => void) => {
  current = fn;
  return () => {
    // The next pane may have mounted before this one was cleaned up.
    if (current === fn) current = null;
  };
};

export const readerRow = (key: ChannelKey): number | null => untrack(() => current?.(key) ?? null);
