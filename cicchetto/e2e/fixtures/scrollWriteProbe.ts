// The scrollback scroll-write spy, extracted from
// `issue625-single-send-scroll-jump.spec.ts` when issue 2031 needed the same
// instrument.
//
// It answers a question no position sampler can: WHO WROTE, and WHEN. #625's
// defect is a second `scrollIntoView` landing ~0.5s after the send, and a
// recorder of positions cannot tell a delayed write apart from a delayed
// layout — both show up as "the number changed late". So this wraps the two
// doors a scroll write can come through (`Element.prototype.scrollIntoView`
// and the `scrollTop` setter) and timestamps each one.
//
// It is a FIXTURE and not a copy in each spec because two specs now assert
// against the same recording, and a second copy is how the two drift into
// disagreeing about what a write is. The page-context globals are namespaced
// away from any one issue number for the same reason.
//
// Page-context only: nothing here changes production behaviour. The wrap is
// installed on the live page and never restored — each spec gets a fresh page,
// so there is nothing to leak into.

import type { Page } from "@playwright/test";
import { PANE_IN_PAGE, type PaneWindow } from "./scrollbackPane";

// One geometry reading of the scrollback container.
export type ScrollSample = {
  readonly t: number;
  readonly fromTail: number;
};

// One observed scroll write, with the position it found the pane at.
export type ScrollWrite = {
  readonly t: number;
  readonly kind: string;
  readonly detail: string;
  readonly before: number;
};

export type ScrollProbeReading = {
  readonly samples: readonly ScrollSample[];
  readonly writes: readonly ScrollWrite[];
};

// Distance from the tail for one sample. The raw float, like
// `scrollbackDistanceFromBottom` — the caller owns the rounding, because the
// caller owns the threshold it is compared against.
export function distanceOf(s: ScrollSample): number {
  return s.fromTail;
}

// The writes that landed more than `graceMs` after the FIRST one.
//
// Measured from the first write and not from probe-install on purpose: the
// send's own latency (the CDP round-trip plus the WS echo) floats the
// legitimate write's absolute timestamp, so an absolute cutoff false-REDs on a
// slow run. The defect IS the gap between two writes, so the gap is what is
// measured.
export function delayedWrites(
  writes: readonly ScrollWrite[],
  graceMs: number,
): readonly ScrollWrite[] {
  const first = writes[0];
  if (first === undefined) return [];
  return writes.filter((w) => w.t - first.t > graceMs);
}

// Install the sampler + write spy on the scrollback container. Call BEFORE the
// action under test.
//
// The sampler records on every native `scroll` event AND on a rAF tick: a
// programmatic write that lands between two scroll events is invisible to the
// event alone, and that write is exactly the one under accusation.
export async function installScrollProbe(page: Page, windowMs: number): Promise<void> {
  await page.evaluate(PANE_IN_PAGE);
  await page.evaluate((windowMsArg) => {
    const { __paneInPage: paneInPage } = window as unknown as PaneWindow;
    const el = document.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
    if (!el) throw new Error("scrollWriteProbe: scrollback container not found");
    type Sample = { t: number; fromTail: number };
    type WriteEvent = { t: number; kind: string; detail: string; before: number };
    const w = window as unknown as {
      __scrollProbeSamples: Sample[];
      __scrollProbeWrites: WriteEvent[];
    };
    w.__scrollProbeSamples = [];
    w.__scrollProbeWrites = [];
    const t0 = performance.now();
    const now = () => performance.now() - t0;

    // Read through the PROTOTYPE descriptor, not `el.scrollTop`: the own
    // property installed below would otherwise make the spy read itself.
    const desc = Object.getOwnPropertyDescriptor(Element.prototype, "scrollTop");
    const getTop = () => (desc?.get ? (desc.get.call(el) as number) : el.scrollTop);

    if (desc?.get && desc?.set) {
      Object.defineProperty(el, "scrollTop", {
        configurable: true,
        get() {
          return desc.get?.call(this);
        },
        set(v: number) {
          w.__scrollProbeWrites.push({
            t: Math.round(now()),
            kind: "scrollTop=",
            detail: String(Math.round(v)),
            before: Math.round(getTop()),
          });
          desc.set?.call(this, v);
        },
      });
    }

    const rawSIV = Element.prototype.scrollIntoView;
    Element.prototype.scrollIntoView = function (arg?: boolean | ScrollIntoViewOptions) {
      // Only writes that move THIS scroller count — `scrollIntoView` on a node
      // elsewhere in the document is somebody else's business.
      if (this === el || el.contains(this as Node)) {
        w.__scrollProbeWrites.push({
          t: Math.round(now()),
          kind: "scrollIntoView",
          detail: JSON.stringify(arg ?? null),
          before: Math.round(getTop()),
        });
      }
      return rawSIV.call(this, arg as ScrollIntoViewOptions);
    };

    const sample = () => {
      w.__scrollProbeSamples.push({
        t: Math.round(now()),
        fromTail: paneInPage(el, null).fromTail,
      });
    };
    sample();
    el.addEventListener("scroll", sample, { passive: true });
    const loop = () => {
      sample();
      if (now() < windowMsArg) requestAnimationFrame(loop);
    };
    requestAnimationFrame(loop);
  }, windowMs);
}

// Read the recording back and print it. On a failure this dump is the whole
// story: `writes` names every write and its timestamp (a delayed double-scroll
// shows as a second entry ~0.5s in), `distances` is the compressed distance-from-the-tail
// timeline with only the frames where the position actually moved.
export async function dumpScrollProbe(page: Page, tag: string): Promise<ScrollProbeReading> {
  const samples = await page.evaluate(
    () => (window as unknown as { __scrollProbeSamples: ScrollSample[] }).__scrollProbeSamples,
  );
  const writes = await page.evaluate(
    () => (window as unknown as { __scrollProbeWrites: ScrollWrite[] }).__scrollProbeWrites,
  );
  const compact: Array<{ t: number; d: number }> = [];
  for (const s of samples) {
    const d = Math.round(distanceOf(s));
    if (d !== compact[compact.length - 1]?.d) compact.push({ t: s.t, d });
  }
  console.log(`[scroll-probe ${tag}] writes=${JSON.stringify(writes)}`);
  console.log(`[scroll-probe ${tag}] distances=${JSON.stringify(compact)}`);
  return { samples, writes };
}
