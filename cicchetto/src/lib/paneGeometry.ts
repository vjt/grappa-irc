// issue 2803 — the one place that knows which way the scrollback is counted.
//
// The pane is `column-reverse`, so the browser counts `scrollTop` from the
// NEWEST row: 0 is the tail and everything above it is negative. Rows added
// above the reader then move nothing, and nothing has to be written while a
// finger or a coasting scroll owns the position (iOS does not keep such a
// write). What comes in or goes away BELOW the reader would move them, and the
// bottom margin of the wrapper takes it up: a negative one makes the new rows
// hang under the end of the pane, a positive one is the space of rows cut.
//
// `scrollHeight` is not used for a position: while rows hang, WebKit counts
// them in it and the other engines do not.
import { TAIL_SUBPIXEL_PX } from "./scrollThresholds";

const wrapper = (list: HTMLElement): HTMLElement => list.firstElementChild as HTMLElement;

const marginOf = (list: HTMLElement): number =>
  Number.parseFloat(wrapper(list).style.marginBottom) || 0;

/** Height of the rows under the end of the pane; negative for rows cut there. */
export const hanging = (list: HTMLElement): number => {
  const margin = marginOf(list);
  return Math.abs(margin) < TAIL_SUBPIXEL_PX ? 0 : -margin;
};

/** Distance to the oldest row held. */
export const fromTop = (list: HTMLElement): number =>
  list.getBoundingClientRect().top - wrapper(list).getBoundingClientRect().top;

/** Distance to the newest row held. */
export const fromTail = (list: HTMLElement): number => hanging(list) - list.scrollTop;

/** The reader's line moved by `shift`: it goes back, without a scroll write. */
export const hold = (list: HTMLElement, shift: number): void => {
  wrapper(list).style.marginBottom = `${marginOf(list) + shift}px`;
};

/** Nothing hangs any more, and the position is whatever that makes it. */
export const release = (list: HTMLElement): void => {
  wrapper(list).style.marginBottom = "";
};

/**
 * What hangs joins the flow, and the reader's line stays. WebKit drops the
 * fraction of a position it is given, and at rest every row that comes in is a
 * write: the fraction stays in the margin, or it would add up (4 px in ten rows,
 * measured).
 */
export const letIn = (list: HTMLElement): void => {
  if (hanging(list) === 0) return;
  const top = list.scrollTop + marginOf(list);
  release(list);
  list.scrollTop = top;
  const rest = top - list.scrollTop;
  if (rest !== 0 && Math.abs(rest) < TAIL_SUBPIXEL_PX) hold(list, rest);
};

/** The newest row held is in view. Past the end is the bounce: not cut short. */
export const toTail = (list: HTMLElement): void => {
  release(list);
  if (list.scrollTop < 0) list.scrollTop = 0;
};

/**
 * The position, written over with itself. A wheel's scroll runs on a place the
 * engine has taken note of, and rows that land above move the origin of a
 * reversed pane without the running scroll hearing of it: the reader is thrown
 * up by the height of those rows. Measured on Linux, on a page with none of our
 * code: Chromium 13 landings of 24, WebKit 21, Firefox none; with the two writes
 * none of 72. The cause is inferred. Chromium has it on file as issue 40766643
 * ("flex: column-reverse breaks addition of new elements when scroll transition
 * is in progress"); no WebKit bug was found. The first write must differ, or the
 * second one is no change.
 */
export const rewrite = (list: HTMLElement): void => {
  const top = list.scrollTop;
  list.scrollTop = top + 1;
  list.scrollTop = top;
};
