// #608 — pure decision core of the single scroll authority. These pin the
// two DOM-free pieces the applier is built on: intent precedence and the
// followMode transition table (the primary reshape — split out of the
// overloaded `atBottom`). Playwright webkit ≠ real iOS scroll, so the
// geometry/decision logic lives here as vitest; the DOM wiring stays in the
// component.

import { describe, expect, test } from "vitest";
import { nextFollowMode, resolveIntent, type ScrollIntent } from "../lib/scrollAuthority";

const K = "freenode #a";
const intent = (kind: ScrollIntent["kind"], over: Partial<ScrollIntent> = {}): ScrollIntent => ({
  kind,
  key: K,
  lifetime: "one-shot",
  ...over,
});

describe("resolveIntent — precedence", () => {
  test("no intents → no winner", () => {
    const r = resolveIntent([], K);
    expect(r.winner).toBeNull();
    expect(r.reason).toBe("no-intent");
  });

  test("a single matching intent wins", () => {
    const r = resolveIntent([intent("tail-follow")], K);
    expect(r.winner?.kind).toBe("tail-follow");
  });

  test("overlay-freeze beats operator-tail (highest precedence)", () => {
    const r = resolveIntent([intent("operator-tail"), intent("overlay-freeze")], K);
    expect(r.winner?.kind).toBe("overlay-freeze");
    expect(r.reason).toContain("overlay-freeze");
  });

  test("operator-tail beats mention-jump, marker-activation and tail-follow", () => {
    const r = resolveIntent(
      [
        intent("tail-follow"),
        intent("marker-activation"),
        intent("mention-jump"),
        intent("operator-tail"),
      ],
      K,
    );
    expect(r.winner?.kind).toBe("operator-tail");
  });

  test("mention-jump beats marker-activation", () => {
    const r = resolveIntent([intent("marker-activation"), intent("mention-jump")], K);
    expect(r.winner?.kind).toBe("mention-jump");
  });

  test("marker-activation beats tail-follow", () => {
    const r = resolveIntent([intent("tail-follow"), intent("marker-activation")], K);
    expect(r.winner?.kind).toBe("marker-activation");
  });

  // issue 2610 — an in-place re-render keeps the reader's line: over the
  // activation's divider re-assert and the tail-follow (a reader at the tail
  // is anchored on the tail), under the jump a tap asks for.
  test("reflow-preserve beats marker-activation and tail-follow, and mention-jump beats it", () => {
    const over = resolveIntent(
      [intent("tail-follow"), intent("marker-activation"), intent("reflow-preserve")],
      K,
    );
    expect(over.winner?.kind).toBe("reflow-preserve");
    const under = resolveIntent([intent("reflow-preserve"), intent("mention-jump")], K);
    expect(under.winner?.kind).toBe("mention-jump");
  });

  test("hold-line is the lowest — tail-follow wins over it", () => {
    const r = resolveIntent([intent("hold-line"), intent("tail-follow")], K);
    expect(r.winner?.kind).toBe("tail-follow");
  });

  test("hold-line wins when it is the only intent", () => {
    const r = resolveIntent([intent("hold-line")], K);
    expect(r.winner?.kind).toBe("hold-line");
  });

  test("foreign-key intents are dropped (a pane switch must not move the new pane)", () => {
    const r = resolveIntent([intent("operator-tail", { key: "freenode #other" })], K);
    expect(r.winner).toBeNull();
    expect(r.reason).toBe("no-intent");
  });

  test("mixed keys: only the current-key intent is considered", () => {
    const r = resolveIntent(
      [intent("overlay-freeze", { key: "freenode #other" }), intent("tail-follow")],
      K,
    );
    expect(r.winner?.kind).toBe("tail-follow");
  });
});

describe("nextFollowMode — transition table", () => {
  test("operator scroll-up turns follow OFF", () => {
    expect(nextFollowMode(true, "scroll-up")).toBe(false);
  });

  test("reaching the tail turns follow ON", () => {
    expect(nextFollowMode(false, "reach-tail")).toBe(true);
  });

  test("sending a message arms follow ON", () => {
    expect(nextFollowMode(false, "send")).toBe(true);
  });

  test("a programmatic content-grow (scrollTop unchanged) leaves follow unchanged", () => {
    expect(nextFollowMode(true, "content-grow")).toBe(true);
    expect(nextFollowMode(false, "content-grow")).toBe(false);
  });
});
