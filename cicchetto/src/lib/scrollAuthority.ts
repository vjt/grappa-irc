// #608 — the single scroll authority, pure decision core.
//
// ScrollbackPane historically had 13 uncoordinated DOM scroll writes
// (`scrollTop =` / `scrollIntoView` / `scrollTo`) arbitrated only by
// whichever effect ran last in a frame — engine-dependent ordering that
// produced the iOS field bugs (#580, #608). The reshape: effects DECLARE an
// intent; ONE applier resolves precedence and owns every DOM write.
//
// This module is the DOM-free core of that applier — the pieces worth
// unit-testing on plain data (Playwright webkit ≠ real iOS scroll, so the
// decision logic is pinned here as vitest; the component owns the DOM I/O):
//   1. intent precedence resolution,
//   2. the followMode transition table (the PRIMARY reshape — `followMode`,
//      the persistent "stick to the tail" intent, split out of the overloaded
//      `atBottom` whose other half is the geometric `atBottomNow`).

// The intent kinds, in precedence order high → low (from the #608 deep
// review). `scroll-up` is deliberately NOT a kind: an operator scroll-up
// turns `followMode` off and writes nothing.
export type ScrollIntentKind =
  | "overlay-freeze" // hold the px captured at overlay-open while a covering overlay is up
  | "operator-tail" // explicit tail: own send / gesture / re-tap
  | "mention-jump" // smooth-scroll to a mention anchor below the fold
  | "reflow-preserve" // keep the reader's line across an in-place re-render (issue 2610)
  | "marker-activation" // jump to the unread divider on window activation
  | "tail-follow" // stick to the tail because followMode is on
  | "hold-line"; // keep the reader's line when rows come in or go away below it

// Sticky intents persist until their end condition (overlay closes, operator
// takes over, followMode turns off); one-shot intents are consumed the frame
// they win. The lifetime is carried so the applier need not re-derive it.
export type ScrollIntentLifetime = "sticky" | "one-shot";

export type ScrollIntent = {
  readonly kind: ScrollIntentKind;
  // Pane key the intent was declared for. The applier drops intents whose key
  // does not match the current pane — the pane instance survives channel↔query
  // switches (shared non-keyed Match), so a leaving window's intent must never
  // move the arriving one (the #219-general key-scope guard, generalised).
  readonly key: string;
  readonly lifetime: ScrollIntentLifetime;
};

// High → low. Index = priority; earlier wins. Single source of truth for the
// ordering the review confirmed:
//   overlay-freeze ▸ operator-tail ▸ mention-jump ▸ reflow-preserve ▸
//   marker-activation ▸ tail-follow ▸ hold-line
//
// issue 2610 — `reflow-preserve` sits over the two content-change intents it
// competes with. Over `tail-follow`: a reader within the bottom band reads as
// the tail and is tailed either way; a follower further up (#1121's, left
// there by lines that arrived under an overlay) reads as a line and keeps it,
// as the issue asks of anyone not at the bottom, until the next arrival tails
// them. Over `marker-activation`: a
// re-render adds and removes no line, so it is not the late load the
// activation latch re-asserts the divider against, and the reader keeps the
// line they were looking at. Under the overlay freeze, which it re-anchors
// instead of fighting (see the pane).
const PRECEDENCE: readonly ScrollIntentKind[] = [
  "overlay-freeze",
  "operator-tail",
  "mention-jump",
  "reflow-preserve",
  "marker-activation",
  "tail-follow",
  "hold-line",
];

export type Resolution = {
  readonly winner: ScrollIntent | null;
  // Dev-log line half: why this intent won (or "no-intent"). The applier logs
  // (intent, winner, reason, geometry) per run so the next field report is a
  // log line, not a guess.
  readonly reason: string;
};

// Resolve the winning intent for `currentKey`. Foreign-key intents are
// dropped; among the rest the highest-precedence kind wins, ties taking the
// first declared. Pure: no DOM, no time, no reactivity.
export function resolveIntent(intents: readonly ScrollIntent[], currentKey: string): Resolution {
  let winner: ScrollIntent | null = null;
  let winnerRank = PRECEDENCE.length;
  for (const it of intents) {
    if (it.key !== currentKey) continue;
    const rank = PRECEDENCE.indexOf(it.kind);
    if (rank !== -1 && rank < winnerRank) {
      winner = it;
      winnerRank = rank;
    }
  }
  if (winner === null) return { winner: null, reason: "no-intent" };
  return { winner, reason: `${winner.kind}@${winnerRank}` };
}

// followMode transition events. Only three edges CHANGE the persistent
// follow intent; `content-grow` (a programmatic grow above the fold, scrollTop
// unchanged — the #168 distinction from an operator scroll-up) is modelled as
// an explicit no-op so the table is exhaustive and a future edit cannot
// silently make a content-grow flip follow.
export type FollowModeEvent = "scroll-up" | "reach-tail" | "send" | "content-grow";

// The transition table. `followMode` turns OFF only on an operator scroll-up,
// and back ON at reach-tail or send.
export function nextFollowMode(current: boolean, event: FollowModeEvent): boolean {
  switch (event) {
    case "scroll-up":
      return false;
    case "reach-tail":
      return true;
    case "send":
      return true;
    case "content-grow":
      return current;
  }
}
