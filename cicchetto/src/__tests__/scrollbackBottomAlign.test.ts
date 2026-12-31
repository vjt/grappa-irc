// issue 2225 — a short scrollback stacks its rows against the composer, not
// under the floating corner controls.
//
// A fresh query holds a handful of rows, the top chrome of a non-channel pane
// takes no height (#985 floats the lone ☰ over a zero-height row) and the
// buffer is too short to scroll, so with a top-aligned `.scrollback` the only
// rows that exist sat exactly in the band the corner controls cover. vjt's
// ruling (#grappa 2026-09-16): «il testo deve iniziare dal basso».
//
// jsdom lays nothing out, so this pins the IDIOM rather than a pixel: the pane
// is a `column-reverse` flex box around ONE child that holds the rows in normal
// order (issue 2803). Its main axis starts at the bottom, so a short buffer lies
// there by itself, and an overflowing one stays reachable to its top. The
// alternatives — `justify-content: flex-end` and an auto margin on a real child —
// each cost this pane or a sibling something once; the negative assertions below
// keep a future edit from re-learning it. The geometry itself is
// `e2e/tests/issue2225-short-scrollback-bottom-aligned.spec.ts`.
import { describe, expect, it } from "vitest";
import { allRules, ruleBody, selectorList } from "./helpers/themeCss";

// A selector whose LAST compound is `.scrollback` (optionally with a
// pseudo-class/element), whatever precedes it: `.scrollback`,
// `.scrollback-pane > .scrollback`, `html.is-ios .scrollback`,
// `.scrollback:focus`. Anchoring at `^` alone would let a descendant-prefixed
// rule end-justify the pane past the guard.
const TARGETS_SCROLLBACK = /(^|[\s>+~])\.scrollback(::?[\w-]+)*$/;

describe("issue 2225 — the scrollback bottom-aligns a short buffer", () => {
  it("`.scrollback` is a reversed flex column", () => {
    const body = ruleBody(".scrollback");
    expect(body).toMatch(/display:\s*flex;/);
    expect(body).toMatch(/flex-direction:\s*column-reverse;/);
  });

  it("the wrapper puts the rows back in their order, at their full height", () => {
    const body = ruleBody(".scrollback-rows");
    expect(body).toMatch(/flex-direction:\s*column;/);
    expect(body).toMatch(/flex-shrink:\s*0;/);
  });

  it("no rule end-justifies the scrollback — that clips the top of a full buffer", () => {
    const offenders = allRules().filter(
      (rule) =>
        selectorList(rule.selectors).some((one) => TARGETS_SCROLLBACK.test(one)) &&
        /justify-content:\s*(flex-end|end)/.test(rule.body),
    );
    expect(offenders).toEqual([]);
  });

  it("no rule overrides a real child's top margin to do the flooring", () => {
    // The first draft used `.scrollback > :first-child { margin-top: auto }`,
    // which outranked `.peer-away-banner`'s own margin and cost it its top gap
    // in a full buffer.
    const offenders = allRules().filter(
      (rule) =>
        selectorList(rule.selectors).some((one) =>
          /^\.scrollback(-rows)?\s*>\s*[^:]*:first-child/.test(one),
        ) && /margin(-top)?:\s*auto/.test(rule.body),
    );
    expect(offenders).toEqual([]);
  });
});
