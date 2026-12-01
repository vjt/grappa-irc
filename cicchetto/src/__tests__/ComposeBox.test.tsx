import { fireEvent, render, screen, waitFor } from "@solidjs/testing-library";
import { createSignal } from "solid-js";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { channelKey } from "../lib/channelKey";
import { fireTouch, fireTouchAt } from "./helpers/touchEvents";

// #904 — the send queue lives in the store, keyed on the window, and
// ComposeBox is a VIEW over it: the spinner, the readOnly refusal and the
// Enter path all read these. Real signals (not plain mock returns) so a flip
// re-renders exactly as the store's own signal does in production.
const [mockSending, setMockSending] = createSignal(false);
const [mockQueueFull, setMockQueueFull] = createSignal(false);

vi.mock("../lib/compose", () => ({
  getDraft: vi.fn(() => ""),
  setDraft: vi.fn(),
  submit: vi.fn(),
  // issue 2611 — a dictated segment goes through the store's own dispatch,
  // never through the buffer.
  sendText: vi.fn(),
  recallPrev: vi.fn(),
  recallNext: vi.fn(),
  tabComplete: vi.fn(),
  // #737 — the per-window paced-drain lock the textarea's readOnly is keyed
  // on. Default false: every pre-existing case is a window nobody is draining.
  isDraining: vi.fn(() => false),
  // #904 — per-window in-flight state + the one-deep queue's full signal.
  isSending: () => mockSending(),
  isQueueFull: () => mockQueueFull(),
  // #1108 — what the draft becomes on the wire. Resolved in the store (it
  // needs the same verb dispatch the send path runs) and pinned there; here
  // it is a boundary, so the view's two affordances can be driven from a
  // known preview.
  draftFramePreview: vi.fn(() => mockFramePreview),
  // issue 2536 — whether the draft a paste leaves is said to an encrypted
  // query's peer, which the paste guard asks (pinned in compose.test.ts).
  // False: every window here is a plain one.
  sentEncrypted: vi.fn(() => false),
  // issue 2584 — the `/` menu's view of the Tab cycle; its behaviour is
  // pinned against the REAL store in ComposeBoxCommandMenu.test.tsx.
  commandCycle: vi.fn(() => null),
}));

let mockFramePreview: { messages: number; remainingBytes: number | null } | null = null;
let mockFrameBudgetBase: number | null = 393;

vi.mock("../lib/isupport", () => ({
  // #1861 — the nick fold is per-network now; the store-reading half
  // lives here. `"ascii"` is the production posture (bahamut/Azzurra).
  casemappingForNetwork: () => "ascii" as const,
  frameBudgetBaseForNetwork: () => mockFrameBudgetBase,
}));

// #1108 — `frameBudgetForTarget` is NOT mocked: turning the published base
// into this window's budget is the view's own job, and mocking it would
// leave the only place the target's byte length is ever subtracted with no
// test at all.

vi.mock("../lib/channelKey", () => ({
  channelKey: (slug: string, name: string) => `${slug} ${name}`,
}));

let mockUploadStateValue: {
  filename: string;
  loaded: number;
  total: number;
  phase?: "transcoding" | "uploading";
  error?: string;
} | null = null;

let mockUploadBatchValue: { index: number; total: number } | null = null;

vi.mock("../lib/uploadOrchestrator", () => {
  const actual = {
    triggerUpload: vi.fn(),
    triggerUploads: vi.fn(),
    cancelUpload: vi.fn(),
    dismissUpload: vi.fn(),
    retryUpload: vi.fn(),
    uploadState: vi.fn(() => mockUploadStateValue),
    uploadBatch: vi.fn(() => mockUploadBatchValue),
  };
  return actual;
});

vi.mock("../lib/uploadHost", async () => {
  const actual = await vi.importActual<typeof import("../lib/uploadHost")>("../lib/uploadHost");
  return actual;
});

let mockWindowState: Record<string, string> = {};
let mockNetworkConnectionState: Record<string, string | undefined> = {};
// issue 2222 — per-slug network kind, so the visitor twins below drive the
// SAME derivation the user cases do. Lazy-read inside the mock factory (the
// `vi.mock` hoists above this declaration), same pattern as the line above.
let mockNetworkKind: Record<string, "user" | "visitor" | undefined> = {};

// #1331 — the seam's reconnect issues the SAME `PATCH /networks/:slug` the
// HomePane chip and the `/connect` slash arm already issue. Only that one
// export is replaced: everything else in `lib/api` stays real, because the
// module is a transitive dependency of half the compose path and a blanket
// factory would silently stub verbs these tests rely on.
const mockPatchNetwork = vi.fn<(...args: unknown[]) => Promise<unknown>>(async () => ({}));

vi.mock("../lib/api", async () => {
  const actual = await vi.importActual<typeof import("../lib/api")>("../lib/api");
  return { ...actual, patchNetwork: (...args: unknown[]) => mockPatchNetwork(...args) };
});

vi.mock("../lib/windowState", () => ({
  windowStateByChannel: () => mockWindowState,
}));

vi.mock("../lib/networks", () => ({
  // #1861 — casemappingForSlug (lib/casemapping.ts) resolves the fold
  // through this map, so the mock has to carry it.
  networkIdBySlug: () => undefined,
  // Bucket F H4 / issue 2222: ComposeBox no longer narrows on `kind` —
  // BOTH network shapes declare `connection_state` non-optional since #211
  // phase 6, and the server's own PATCH door is subject-agnostic ("visitors
  // park/reconnect a network through it", NetworksController moduledoc).
  // `mockNetworkKind` flips the discriminator so the visitor twins run the
  // SAME assertions. Default to "connected" when the per-test override is
  // absent so the not-greyed branch is the baseline.
  networkBySlug: (slug: string) => ({
    kind: mockNetworkKind[slug] ?? "user",
    id: 1,
    slug,
    nick: "vjt",
    inserted_at: "",
    updated_at: "",
    connection_state: mockNetworkConnectionState[slug] ?? "connected",
    connection_state_reason: null,
    connection_state_changed_at: null,
  }),
}));

// issue 2611 — the dictation boundary. The mic's availability is a browser
// answer, so it is driven from here; the session itself is pinned against the
// real state machine in voiceDictation.test.ts. Default: not available, which
// is also what jsdom gives every pre-existing case (no SpeechRecognition).
const [mockDictationAvailable, setMockDictationAvailable] = createSignal<boolean | null>(false);
const [mockDictating, setMockDictating] = createSignal(false);
const mockCheckDictation = vi.fn(async () => mockDictationAvailable() === true);
// The real `startDictation` asks the engine before it starts; the mock does
// the same, so a press's whole chain is observable from here.
const mockStartDictation = vi.fn(async (_send: unknown) => {
  await mockCheckDictation();
});
const mockStopDictation = vi.fn();
const mockProbeDictation = vi.fn();
// The press pays for a downloadable model (`ensureDictationModel`); the mock
// says the model is there unless a case says otherwise.
const mockEnsureModel = vi.fn(async () => mockDictationAvailable() === true);

vi.mock("../lib/voiceDictation", () => ({
  dictationAvailable: () => mockDictationAvailable(),
  dictationState: () =>
    mockDictating()
      ? { phase: "listening", startedAt: 0, nextSendAt: 0, interim: "" }
      : { phase: "idle" },
  checkDictation: () => mockCheckDictation(),
  ensureDictationModel: () => mockEnsureModel(),
  probeDictation: () => mockProbeDictation(),
  startDictation: (send: (text: string) => void) => mockStartDictation(send),
  stopDictation: (...args: unknown[]) => mockStopDictation(...args),
  DICTATION_PREFIX: "🔊 ",
  SEGMENT_MS: 15_000,
  SESSION_MS: 60_000,
}));

import ComposeBox from "../ComposeBox";
// issue 2356 — the REAL diag ring and its flag: the gesture lines are the
// thing under test, so neither is mocked.
import { DIAG_FLAG_KEY } from "../DiagFloat";
// #1331 — the reconnect reads the REAL token store (the seam calls
// `token()` exactly as every other authed verb does); the mock stops at the
// network boundary.
import { setToken } from "../lib/auth";
// #1226 — the REAL away store, not a mock: it is the production feed for the
// seam (userTopic's `away_confirmed` arm calls exactly this setter).
import { setAwayState } from "../lib/awayStatus";
// Static handle on the mocked module (vi.mock is hoisted, so this IS the
// mock). The older cases reach for it via `await import` case-by-case; the
// #925 block asserts on `submit` in every one of its tests.
import * as compose_ from "../lib/compose";
// #80 — the paste flood guard reuses the REAL confirm-dialog store (not a
// mock): ComposeBox calls requestConfirm, and these tests assert on the
// store signal + drive accept/dismiss exactly as ConfirmModal.test.tsx does.
import {
  acceptConfirm,
  chooseAlternative,
  confirmRequest,
  dismissConfirm,
} from "../lib/confirmDialog";
import { diagLog } from "../lib/diagLog";
// issue 2467 — the REAL keyboard-preserve listeners, installed as main.tsx
// installs them: the focus release the paperclip relies on lives there.
import { installKeyboardPreserve } from "../lib/keepKeyboard";
// issue 2465 — the REAL shell touch guard, installed here exactly as Shell
// installs it: the cure for the reported pan lives there, not in ComposeBox.
import { installShellTouchGuard } from "../lib/overlayScrollLock";

beforeEach(() => {
  vi.clearAllMocks();
  mockWindowState = {};
  mockNetworkConnectionState = {};
  mockNetworkKind = {};
  mockUploadStateValue = null;
  mockUploadBatchValue = null;
  // Reset the module-singleton confirm-dialog store so a prior test's
  // pending request never leaks into the next one.
  dismissConfirm();
  setMockSending(false);
  setMockQueueFull(false);
  mockFramePreview = null;
  mockFrameBudgetBase = 393;
  setMockDictationAvailable(false);
  setMockDictating(false);
  setToken(null);
});

describe("ComposeBox", () => {
  it("renders a textarea + send button with channel placeholder", () => {
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    expect(screen.getByPlaceholderText(/message #a/i)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /send/i })).toBeInTheDocument();
  });

  // #1008 — the composer is PROSE, and the two attributes fall on opposite
  // sides of that line. `autocapitalize="none"` is right and stays: with no
  // attribute WebKit applies `sentences` and the box upper-cases nicks,
  // channel names and `/commands`. `autocorrect="off"` was copied in beside
  // it from the identifier inputs and shipped in v0.13.3; on WebKit it also
  // kills the QuickType predictive bar, which made the box unusable on a
  // phone.
  //
  // The composer had NO attribute guard at all before this — `6a12346e`
  // added the pair and touched no test — so this is the first one, and it
  // exists to stop the pair being re-copied wholesale. The identifier half
  // of the contrast is already pinned, and deliberately stays pinned, by
  // `Login.test.tsx`'s "keeps autocapitalize/autocorrect/spellcheck/
  // autocomplete on the nick field".
  //
  // What this canNOT witness: whether the predictive bar actually appears.
  // jsdom has no iOS text-input UI and neither does Playwright's webkit.
  // This asserts the DOM attribute that governs it, nothing more; the
  // acceptance criterion is a device check.
  it("#1008 — composer keeps autocapitalize=none but carries NO autocorrect (prose, not an identifier)", () => {
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i);

    expect(ta).toHaveAttribute("autocapitalize", "none");
    expect(ta.hasAttribute("autocorrect")).toBe(false);
    // `spellcheck` is the attribute that already sat on the prose side of
    // this line; it must not have been dragged off it either.
    expect(ta.hasAttribute("spellcheck")).toBe(false);
  });

  // UX-6 bucket F (2026-05-21) — send button reshaped: aria-label +
  // SVG paper-plane glyph (vjt iPhone-dogfood Bug 7). SVG (not a
  // Unicode codepoint) so the glyph survives Linux/Windows monospace
  // font-stack fallback — `.compose-box button` inherits `--font-mono`
  // whose Consolas/Liberation/DejaVu members lack Dingbats glyphs.
  it("UX-6-F — send button uses SVG glyph + aria-label, NOT literal 'send' text", () => {
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const btn = screen.getByRole("button", { name: /send message/i });
    expect(btn.getAttribute("aria-label")).toMatch(/send message/i);
    // Visible label is the SVG glyph, not text. Pre-bucket textContent
    // was "send"; post-bucket it's empty (SVG children carry no text).
    expect(btn.textContent?.trim()).toBe("");
    expect(btn.querySelector("[data-testid='compose-send-glyph']")).not.toBeNull();
  });

  // #241 — animated spinner on the send button during the in-flight send
  // window. The `sending` signal is POST-scoped: doSubmit → submit →
  // sendMessage's apiSendMessage POST, resolving on the 201 ack (the server
  // persists+broadcasts atomically, so the 201 is a real ack, not an
  // optimistic guess). While in flight the paper-plane arrow is swapped for
  // a CSS spinner; on resolution the arrow returns. Driven through the REAL
  // send path (Enter → doSubmit → the mocked submit held pending) and
  // asserting the VISIBLE arrow↔spinner swap — not the internal signal.
  it("#241 — send button swaps arrow→spinner while a send is in flight, reverts on resolve", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.getDraft).mockReturnValue("hello");
    // Deferred submit standing in for the store: #904 moved the in-flight
    // truth OUT of this component (a local `sending()` dies on unmount and
    // follows the operator to the wrong window), so the mock raises and
    // lowers the per-window flag exactly where the store does.
    let resolveSubmit: (r: { ok: true }) => void = () => {};
    vi.mocked(compose.submit).mockImplementation(() => {
      setMockSending(true);
      return new Promise<{ ok: true }>((res) => {
        resolveSubmit = (r) => {
          setMockSending(false);
          res(r);
        };
      });
    });
    try {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const btn = screen.getByRole("button", { name: /send message/i });

      // Idle: arrow present, spinner absent, not aria-busy.
      expect(btn.querySelector("[data-testid='compose-send-glyph']")).not.toBeNull();
      expect(btn.querySelector("[data-testid='compose-send-spinner']")).toBeNull();
      expect(btn.getAttribute("aria-busy")).not.toBe("true");

      // Fire the real send path (Enter → doSubmit).
      fireEvent.keyDown(screen.getByPlaceholderText(/message #a/i), { key: "Enter" });

      // In-flight: spinner present, arrow gone, aria-busy exposed to AT.
      await screen.findByTestId("compose-send-spinner");
      expect(btn.querySelector("[data-testid='compose-send-glyph']")).toBeNull();
      expect(btn.getAttribute("aria-busy")).toBe("true");

      // Resolve the POST ack → arrow returns, spinner gone, no longer busy.
      resolveSubmit({ ok: true });
      await waitFor(() => {
        expect(btn.querySelector("[data-testid='compose-send-glyph']")).not.toBeNull();
      });
      expect(btn.querySelector("[data-testid='compose-send-spinner']")).toBeNull();
      expect(btn.getAttribute("aria-busy")).not.toBe("true");
    } finally {
      vi.mocked(compose.getDraft).mockReturnValue("");
    }
  });

  // #925 — the send button's activation path. Two independent contracts:
  //
  //   focus retention (#59) rides `mousedown`, never `pointerdown` — the
  //   invariant lib/keepKeyboard.ts was written to enforce;
  //
  //   activation rides `pointerup`, so a press that iOS declines to
  //   synthesize mouse events for still sends. The synthetic click that
  //   follows a normal tap must NOT send a second time.
  //
  // Needs a non-empty draft throughout — an empty one is refused at the top
  // of the activation handler, so no send would go out to assert on. (Before
  // #1059 the refusal was the `disabled` attribute, and the button was inert
  // rather than refusing; the sibling block below is why that changed.)
  // jsdom's getBoundingClientRect returns an all-zero rect, which the
  // release-inside guard reads as "the pointer came up off the button".
  // Give the button a real box so the geometry under test is the one the
  // production predicate sees, not a degenerate one.
  const BUTTON_RECT = { left: 300, right: 344, top: 500, bottom: 544 };

  function renderBoxedButton(): HTMLElement {
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const btn = screen.getByRole("button", { name: /send message/i });
    Object.defineProperty(btn, "getBoundingClientRect", {
      configurable: true,
      value: () => ({
        ...BUTTON_RECT,
        width: BUTTON_RECT.right - BUTTON_RECT.left,
        height: BUTTON_RECT.bottom - BUTTON_RECT.top,
        x: BUTTON_RECT.left,
        y: BUTTON_RECT.top,
        toJSON() {},
      }),
    });
    return btn;
  }

  // jsdom's PointerEvent constructor is unreliable (same workaround as
  // ResizeHandle.test.tsx): a MouseEvent carries every field the handlers
  // read — clientX/clientY, pointerId, preventDefault.
  function pointer(type: string, x: number, y: number): Event {
    const e = new MouseEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y });
    Object.defineProperty(e, "pointerId", { value: 1 });
    return e;
  }

  const CENTRE: [number, number] = [322, 522];

  describe("#925 — send button activation", () => {
    beforeEach(() => {
      vi.mocked(compose_.getDraft).mockReturnValue("hi");
      vi.mocked(compose_.submit).mockResolvedValue({ ok: true });
    });

    it("does NOT cancel pointerdown — that is the gesture-start signal", () => {
      const btn = renderBoxedButton();
      const e = pointer("pointerdown", ...CENTRE);
      btn.dispatchEvent(e);
      expect(e.defaultPrevented).toBe(false);
    });

    it("#59 — cancels mousedown instead, so focus never leaves the textarea", () => {
      const btn = renderBoxedButton();
      const e = new MouseEvent("mousedown", { bubbles: true, cancelable: true });
      btn.dispatchEvent(e);
      expect(e.defaultPrevented).toBe(true);
    });

    it("sends on pointerup, without waiting for a click", () => {
      const btn = renderBoxedButton();
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));
      expect(compose_.submit).toHaveBeenCalledTimes(1);
    });

    it("swallows the synthetic click that follows, so a tap sends ONCE", () => {
      const btn = renderBoxedButton();
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));
      // detail=1 is what a pointer-generated click reports.
      const click = new MouseEvent("click", { bubbles: true, cancelable: true, detail: 1 });
      btn.dispatchEvent(click);
      expect(compose_.submit).toHaveBeenCalledTimes(1);
      expect(click.defaultPrevented).toBe(true);
    });

    it("lets a keyboard activation through even while the swallow is armed", () => {
      // A keyboard click reports detail 0 and carries no pointerup to have
      // sent for it, so swallowing it would drop the send outright. Armed
      // first, deliberately: this is the state a click-less pointer send
      // leaves behind, and the one an Enter must survive.
      const btn = renderBoxedButton();
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));
      const click = new MouseEvent("click", { bubbles: true, cancelable: true, detail: 0 });
      btn.dispatchEvent(click);
      expect(click.defaultPrevented).toBe(false);
      // The form's own onSubmit carries the send for this path; the button
      // must simply keep out of the way of its default activation behaviour.
      // Pinned, not assumed: the click's default action really does reach the
      // form, so the send happens (the pointer press above was the first).
      expect(compose_.submit).toHaveBeenCalledTimes(2);
    });

    it("does not send when the finger slides off the button before release", () => {
      const btn = renderBoxedButton();
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", BUTTON_RECT.left - 60, BUTTON_RECT.top - 60));
      expect(compose_.submit).not.toHaveBeenCalled();
    });

    it("re-arms after a press that produced no click, so the next tap still sends", () => {
      const btn = renderBoxedButton();
      // First press: sends on pointerup, and iOS synthesizes no click for it.
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));
      // Second press: the swallow flag must not still be armed from the first,
      // or this tap's own click would be eaten as a duplicate.
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));
      expect(compose_.submit).toHaveBeenCalledTimes(2);
    });

    it("ignores a pointerup whose pointerdown never landed on the button", () => {
      const btn = renderBoxedButton();
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));
      expect(compose_.submit).not.toHaveBeenCalled();
    });
  });

  // #1059 — the invariant #925 broke: the send button must remain a
  // MOUSE-EVENT TARGET across its own activation, because that is where the
  // #59 keyboard-preserve cancel lives (`onMouseDown` → preventDefault, plus
  // the document-level keepKeyboard capture listener on iOS). A tap on iOS
  // runs `pointerup` → `mousedown` → `mouseup` → `click`; #925 moved the send
  // from `click` (after the mousedown) to `pointerup` (before it), so the
  // draft-clear the send performs now lands BETWEEN the two. While the
  // refusal was spelled `disabled`, that clear turned the button into a
  // disabled form control mid-tap, and a browser does not dispatch mouse
  // events to one — the cancel never ran and iOS collapsed the keyboard.
  //
  // WHAT THESE TESTS CAN AND CANNOT SEE. jsdom does NOT reproduce the
  // suppression: measured here, `dispatchEvent(new MouseEvent("mousedown"))`
  // on a `disabled` button runs both the element's own handler and a
  // document-level capture listener (only `.click()` is suppressed). So a
  // test phrased as "the mousedown still reaches the cancel" passes on the
  // BROKEN code too — a guard that cannot fail. These assert the INVARIANT
  // instead of the symptom: the button is never a disabled form control, at
  // rest or at the instant of activation. The symptom itself — a real
  // keyboard on real WebKit — is device-only and is NOT claimed here.
  describe("#1059 — the send button stays a mouse-event target", () => {
    beforeEach(() => {
      vi.mocked(compose_.submit).mockResolvedValue({ ok: true });
    });

    afterEach(() => {
      vi.mocked(compose_.getDraft).mockReturnValue("");
    });

    it("expresses an empty draft with aria-disabled, never the disabled attribute", () => {
      vi.mocked(compose_.getDraft).mockReturnValue("");
      const btn = renderBoxedButton();
      expect(btn.hasAttribute("disabled")).toBe(false);
      expect(btn.getAttribute("aria-disabled")).toBe("true");
    });

    it("drops aria-disabled once the draft has something to send", () => {
      vi.mocked(compose_.getDraft).mockReturnValue("hi");
      const btn = renderBoxedButton();
      expect(btn.hasAttribute("disabled")).toBe(false);
      expect(btn.getAttribute("aria-disabled")).toBe("false");
    });

    it("is still a mouse-event target immediately after its own activation empties the draft", () => {
      // The production pump takes the text out of the draft SYNCHRONOUSLY, at
      // the head of `submit` (`takeDraft(key)`, ahead of its first await), so
      // the emptied draft is observable before the pointerup handler returns
      // — which is precisely why the flip lands inside the tap. Mirror that
      // here: an async function body runs synchronously up to its first
      // await, so this write happens inside `doSubmit`'s call to `submit`.
      const [draft, setDraft_] = createSignal("hi");
      vi.mocked(compose_.getDraft).mockImplementation(() => draft());
      vi.mocked(compose_.submit).mockImplementation(async () => {
        setDraft_("");
        return { ok: true };
      });

      const btn = renderBoxedButton();
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));

      // The send went out…
      expect(compose_.submit).toHaveBeenCalledTimes(1);
      // …and the draft it emptied greyed the button without withdrawing it
      // from mouse-event dispatch, so the `mousedown` that follows this
      // pointerup still reaches the #59 cancel.
      expect(draft()).toBe("");
      expect(btn.getAttribute("aria-disabled")).toBe("true");
      expect(btn.hasAttribute("disabled")).toBe(false);
    });

    // The two below reach the MECHANISM, not just the attribute, and they can
    // do so in jsdom for a reason that is worth stating: Solid DELEGATES
    // `mousedown` (it is in dom-expressions' DelegatedEvents set) and its
    // delegated dispatcher skips a node's handler when `node.disabled` —
    // `if (handler && !node.disabled)`, solid-js/web eventHandler. So the #59
    // cancel dies on a disabled send button in EVERY browser, not only where
    // the browser itself withholds the event. That is also the answer to the
    // Android half #1059 left open: `keepKeyboard` is isIos()-gated, so this
    // per-button handler is Android's only protection, and Solid's guard is
    // not platform-conditional. Measured here, not read off a spec.
    it("still cancels the mousedown with an empty draft — the #59 guard must not be inert at rest", () => {
      vi.mocked(compose_.getDraft).mockReturnValue("");
      const btn = renderBoxedButton();
      const md = new MouseEvent("mousedown", { bubbles: true, cancelable: true });
      btn.dispatchEvent(md);
      expect(md.defaultPrevented).toBe(true);
    });

    it("still cancels the mousedown that FOLLOWS its own send — the #1059 tap, in order", () => {
      // The real iOS tap: pointerup → mousedown → mouseup → click. #925 put
      // the send on the first of those, so by the time the second arrives the
      // draft is already empty. Replay exactly that and require the cancel to
      // survive it — this is the sequence the reporter's keyboard died on.
      const [draft, setDraft_] = createSignal("hi");
      vi.mocked(compose_.getDraft).mockImplementation(() => draft());
      vi.mocked(compose_.submit).mockImplementation(async () => {
        setDraft_("");
        return { ok: true };
      });

      const btn = renderBoxedButton();
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));
      expect(draft()).toBe("");

      const md = new MouseEvent("mousedown", { bubbles: true, cancelable: true });
      btn.dispatchEvent(md);
      expect(md.defaultPrevented).toBe(true);
    });

    it("refuses an activation on an empty draft at the control, not at the pump", () => {
      // Keeping the button enabled means a real browser now DOES deliver this
      // pointerup (before the fix the control was inert), so the refusal has
      // to be expressed in the handler. The pump would also no-op an empty
      // body, but a send that reaches it has already burned the swallow flag
      // and the in-flight slot.
      vi.mocked(compose_.getDraft).mockReturnValue("   ");
      const btn = renderBoxedButton();
      btn.dispatchEvent(pointer("pointerdown", ...CENTRE));
      btn.dispatchEvent(pointer("pointerup", ...CENTRE));
      expect(compose_.submit).not.toHaveBeenCalled();
    });
  });

  it("typing fires compose.setDraft", async () => {
    const compose = await import("../lib/compose");
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    fireEvent.input(screen.getByPlaceholderText(/message #a/i), {
      target: { value: "hi" },
    });
    expect(compose.setDraft).toHaveBeenCalled();
  });

  it("Enter (no shift) submits", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.submit).mockResolvedValue({ ok: true });
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i);
    fireEvent.keyDown(ta, { key: "Enter" });
    expect(compose.submit).toHaveBeenCalledWith(expect.anything(), "freenode", "#a");
  });

  // #974 — every Enter variant SENDS, modifier or not. vjt's 2026-08-07 ruling
  // reverses his 2026-08-06 one: the refusal is gone, notice and all. Whatever
  // arms `shiftKey` on the reporter's device (still unknown, and deliberately
  // not diagnosed) can no longer eat the message. Ctrl+Enter and Cmd+Enter
  // already fell through to submit, so this makes the handling uniform rather
  // than adding a case. Outside an encrypted query (issue 2589, below) paste
  // stays the ONE route a multi-line body takes into the box, and paste is
  // still guarded.
  it("#974 — Shift+Enter submits, and says nothing about multi-line", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.submit).mockResolvedValue({ ok: true });
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i);
    const ev = new KeyboardEvent("keydown", {
      key: "Enter",
      shiftKey: true,
      bubbles: true,
      cancelable: true,
    });
    ta.dispatchEvent(ev);
    expect(compose.submit).toHaveBeenCalledWith(expect.anything(), "freenode", "#a");
    // preventDefault SURVIVES the reversal: it is what stops the textarea from
    // inserting its own line break, which would otherwise land in the box
    // AFTER the async submit has cleared the draft.
    expect(ev.defaultPrevented).toBe(true);
    // The refusal copy is gone from the product, not merely un-asserted.
    expect(screen.queryByText("IRC does not support multi-line messages")).toBeNull();
  });

  // #974 — the reason `preventDefault` SURVIVES the reversal. In a real
  // browser an un-prevented Enter keydown on a textarea inserts "\n" and
  // fires `input`, which is how the newline would reach the draft store —
  // AFTER the async submit has cleared it, leaving a stray line break in a
  // freshly-emptied composer. jsdom implements no such default action, so the
  // test applies it EXACTLY when the handler let the event through. What is
  // measured is `setDraft`: the store write is the observable half of the
  // stranding (the rendered value is not — `getDraft` is a static mock here,
  // so the textarea would read empty either way; the real-browser proof is
  // the e2e).
  it("#974 — no newline reaches the draft store on the send keystroke", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.getDraft).mockReturnValue("hello");
    vi.mocked(compose.submit).mockResolvedValue({ ok: true });
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    const ev = new KeyboardEvent("keydown", {
      key: "Enter",
      shiftKey: true,
      bubbles: true,
      cancelable: true,
    });
    ta.dispatchEvent(ev);
    if (!ev.defaultPrevented) {
      fireEvent.input(ta, { target: { value: "hello\n" } });
    }
    expect(compose.submit).toHaveBeenCalledTimes(1);
    expect(compose.setDraft).not.toHaveBeenCalled();
  });

  // issue 2589 — the ONE exception to #974, asked for by vjt knowing #974: in
  // an encrypted query Shift+Enter is a line break. The body travels inside
  // an E2E envelope, not as the PRIVMSG text, so a newline in it is no CRLF
  // on the wire, and the store sends the whole draft as one message
  // (compose.test.ts, "sends a body of several lines as the one message it
  // is"). Every other window keeps #974, and the #974 cases above stay as
  // they are. The real-browser proof (the newline lands in the box, the line
  // reads as two) is the e2e, issue2589-encrypted-shift-enter.spec.ts.
  describe("issue 2589 — Shift+Enter in an encrypted query is a line break", () => {
    const E2E_WINDOW = "$e2e:Bob";
    const shiftEnter = (chord: Partial<KeyboardEventInit>) =>
      new KeyboardEvent("keydown", {
        key: "Enter",
        shiftKey: true,
        bubbles: true,
        cancelable: true,
        ...chord,
      });
    const composer = () =>
      screen.getByRole("textbox", { name: "compose message" }) as HTMLTextAreaElement;

    afterEach(() => {
      vi.mocked(compose_.getDraft).mockReturnValue("");
    });

    // jsdom has no default action for the key, so what is read here is that
    // the keystroke is LEFT to the textarea (not cancelled, nothing sent); the
    // line break it then inserts is the e2e's to see.
    it("does not submit, and leaves the keystroke to the textarea", () => {
      vi.mocked(compose_.getDraft).mockReturnValue("riga uno");
      vi.mocked(compose_.submit).mockResolvedValue({ ok: true });
      render(() => <ComposeBox networkSlug="freenode" channelName={E2E_WINDOW} />);
      const ev = shiftEnter({});
      composer().dispatchEvent(ev);
      expect(ev.defaultPrevented).toBe(false);
      expect(compose_.submit).not.toHaveBeenCalled();
    });

    // A chord is not a bare Shift: Ctrl, Cmd or Alt held too keeps sending,
    // as #974 has it, instead of falling to whatever the engine does with it.
    it.each([
      ["Ctrl", { ctrlKey: true }],
      ["Cmd", { metaKey: true }],
      ["Alt", { altKey: true }],
    ])("%s+Shift+Enter still sends there", (_name, chord) => {
      vi.mocked(compose_.getDraft).mockReturnValue("riga uno");
      vi.mocked(compose_.submit).mockResolvedValue({ ok: true });
      render(() => <ComposeBox networkSlug="freenode" channelName={E2E_WINDOW} />);
      const ev = shiftEnter(chord);
      composer().dispatchEvent(ev);
      expect(compose_.submit).toHaveBeenCalledWith(
        `freenode ${E2E_WINDOW}`,
        "freenode",
        E2E_WINDOW,
      );
      expect(ev.defaultPrevented).toBe(true);
    });

    it("Enter still sends there, the body of several lines in one submit", () => {
      vi.mocked(compose_.getDraft).mockReturnValue("riga uno\nriga due");
      vi.mocked(compose_.submit).mockResolvedValue({ ok: true });
      render(() => <ComposeBox networkSlug="freenode" channelName={E2E_WINDOW} />);
      const ev = new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true });
      composer().dispatchEvent(ev);
      expect(compose_.submit).toHaveBeenCalledTimes(1);
      expect(compose_.submit).toHaveBeenCalledWith(
        `freenode ${E2E_WINDOW}`,
        "freenode",
        E2E_WINDOW,
      );
      expect(ev.defaultPrevented).toBe(true);
    });

    it("in a plain query with the same peer Shift+Enter still sends (#974)", () => {
      vi.mocked(compose_.submit).mockResolvedValue({ ok: true });
      render(() => <ComposeBox networkSlug="freenode" channelName="Bob" />);
      const ev = shiftEnter({});
      composer().dispatchEvent(ev);
      expect(compose_.submit).toHaveBeenCalledWith("freenode Bob", "freenode", "Bob");
      expect(ev.defaultPrevented).toBe(true);
    });

    // The arrows already read the draft's own newlines: a typed one behaves
    // as a pasted one did, moving the caret instead of walking the history.
    it("the arrows move between the typed lines, and walk the history only from the edges", () => {
      vi.mocked(compose_.getDraft).mockReturnValue("riga uno\nriga due");
      render(() => <ComposeBox networkSlug="freenode" channelName={E2E_WINDOW} />);
      const ta = composer();
      const second = "riga uno\n".length + 2;

      ta.setSelectionRange(second, second);
      fireEvent.keyDown(ta, { key: "ArrowUp" });
      expect(compose_.recallPrev).not.toHaveBeenCalled();
      ta.setSelectionRange(2, 2);
      fireEvent.keyDown(ta, { key: "ArrowDown" });
      expect(compose_.recallNext).not.toHaveBeenCalled();

      ta.setSelectionRange(2, 2);
      fireEvent.keyDown(ta, { key: "ArrowUp" });
      expect(compose_.recallPrev).toHaveBeenCalledTimes(1);
      ta.setSelectionRange(second, second);
      fireEvent.keyDown(ta, { key: "ArrowDown" });
      expect(compose_.recallNext).toHaveBeenCalledTimes(1);
    });
  });

  // issue 2041 — an IME (Japanese, Chinese, Korean, and every other
  // compose-based input) delivers the Enter that COMMITS THE CANDIDATE to the
  // page as an ordinary keydown with `key: "Enter"`. `isComposing` is the only
  // thing separating it from a real send. Two things go wrong without the
  // check, and the second is the worse one: the half-typed line is sent, AND
  // `preventDefault` eats the keystroke the IME was waiting for, so the word
  // is never finished either.
  //
  // The SAME guard sits on TopicBar, from the SAME predicate
  // (`lib/imeComposition`) — the issue was filed on both surfaces at once so
  // this chord could not grow a second semantics on the second one.
  //
  // The guard is at the TOP of the handler rather than inside the Enter
  // branch, and the arrow case below is why: EVERY branch here is a verb that
  // competes with the IME for the keystroke (Enter commits a candidate, the
  // arrows walk the candidate list). One guard is both the smaller diff and
  // the wider fix. Only the Enter half is what issue 2041 claims; the arrow
  // half comes out of the placement and is asserted so it stays.
  describe("issue 2041 — a keystroke inside an IME composition is not ours", () => {
    it("the Enter that commits an IME candidate does NOT submit", async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.submit).mockResolvedValue({ ok: true });
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      const ev = new KeyboardEvent("keydown", {
        key: "Enter",
        isComposing: true,
        bubbles: true,
        cancelable: true,
      });
      ta.dispatchEvent(ev);
      expect(compose.submit).not.toHaveBeenCalled();
      // NOT cancelled: eating the keystroke is the second half of the bug —
      // the IME needs this Enter to commit the candidate.
      expect(ev.defaultPrevented).toBe(false);
    });

    it("Shift+Enter inside a composition does not submit either", async () => {
      // #974 made EVERY Enter a send key, modifier included — which is exactly
      // why the IME guard has to sit above the chord, not inside one arm.
      const compose = await import("../lib/compose");
      vi.mocked(compose.submit).mockResolvedValue({ ok: true });
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      const ev = new KeyboardEvent("keydown", {
        key: "Enter",
        shiftKey: true,
        isComposing: true,
        bubbles: true,
        cancelable: true,
      });
      ta.dispatchEvent(ev);
      expect(compose.submit).not.toHaveBeenCalled();
      expect(ev.defaultPrevented).toBe(false);
    });

    it("the arrows walk the IME candidate list, not the send history", async () => {
      const compose = await import("../lib/compose");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      fireEvent.keyDown(ta, { key: "ArrowUp", isComposing: true });
      fireEvent.keyDown(ta, { key: "ArrowDown", isComposing: true });
      expect(compose.recallPrev).not.toHaveBeenCalled();
      expect(compose.recallNext).not.toHaveBeenCalled();
    });

    it("a plain Enter with no composition still submits — the guard is not a mute", async () => {
      // The negative control. A guard that refused everything would pass the
      // three tests above and break the product.
      const compose = await import("../lib/compose");
      vi.mocked(compose.submit).mockResolvedValue({ ok: true });
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      fireEvent.keyDown(ta, { key: "Enter", isComposing: false });
      expect(compose.submit).toHaveBeenCalledWith(expect.anything(), "freenode", "#a");
    });
  });

  it("Up arrow on first-line cursor calls recallPrev", async () => {
    const compose = await import("../lib/compose");
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i);
    fireEvent.keyDown(ta, { key: "ArrowUp" });
    expect(compose.recallPrev).toHaveBeenCalled();
  });

  it("Down arrow on last-line cursor calls recallNext", async () => {
    const compose = await import("../lib/compose");
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i);
    fireEvent.keyDown(ta, { key: "ArrowDown" });
    expect(compose.recallNext).toHaveBeenCalled();
  });

  // ----------------------------------------------------------------
  // #203 — swipe-up recall parity with keydown ArrowUp on an EMPTY
  // compose.
  //
  // #178 gated BOTH gesture-recall directions on a non-empty draft to
  // kill a fast up-flick over an empty compose accidentally pulling an
  // old sent line in. But the compose textarea is rows=1 — an empty one
  // has NOTHING to scroll (the scrollback pane is a separate touch
  // surface), so the "empty up-flick is a scroll/look gesture" premise
  // doesn't hold there: the only coherent intent is recall, exactly
  // like the physical ArrowUp key (which #178 left recalling on empty).
  // #203 restores that swipe≡ArrowUp parity for swipe-UP while KEEPING
  // #178's non-empty gate on swipe-DOWN (recall-next).
  //
  // These drive the real touch handler wiring (onTouchStart → claim on
  // touchmove → touchend → gestureAction → recall). jsdom has no
  // TouchEvent/Touch constructor, so we dispatch plain Events with
  // touches/changedTouches shaped on — the handlers only read
  // `.length`, `[0]`, `.clientX`, `.clientY` (same faking pattern the
  // upload tests use for ClipboardEvent). An empty rows=1 textarea sits
  // at BOTH scroll edges in jsdom (scrollHeight/clientHeight/scrollTop
  // all 0), so any vertical flick claims — mirroring a real short draft.
  describe("#203 — empty-compose gesture recall parity", () => {
    type Pt = { clientX: number; clientY: number };
    const touchEvent = (type: string, pts: Pt[]): Event => {
      const ev = new Event(type, { bubbles: true, cancelable: true });
      const ended = type === "touchend";
      Object.defineProperty(ev, "touches", { value: ended ? [] : pts });
      Object.defineProperty(ev, "targetTouches", { value: ended ? [] : pts });
      Object.defineProperty(ev, "changedTouches", { value: pts });
      return ev;
    };

    // Fast vertical flick from (x,startY) to (x,endY): touchstart, one
    // claiming touchmove past the slop, then a same-tick touchend so the
    // #123 velocity gate reads it as a flick (elapsed ≈ 0 → fast).
    const flick = (ta: Element, startY: number, endY: number): void => {
      const x = 100;
      ta.dispatchEvent(touchEvent("touchstart", [{ clientX: x, clientY: startY }]));
      ta.dispatchEvent(touchEvent("touchmove", [{ clientX: x, clientY: endY }]));
      ta.dispatchEvent(touchEvent("touchend", [{ clientX: x, clientY: endY }]));
    };

    it("fast swipe-UP over an EMPTY compose calls recallPrev (parity with ArrowUp)", async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue(""); // empty draft
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      flick(ta, 300, 220); // up: dy = -80
      expect(compose.recallPrev).toHaveBeenCalled();
    });

    it("fast swipe-UP over a NON-empty compose still calls recallPrev (#178 affordance preserved)", async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue("half-typed");
      try {
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i);
        flick(ta, 300, 220);
        expect(compose.recallPrev).toHaveBeenCalled();
      } finally {
        vi.mocked(compose.getDraft).mockReturnValue("");
      }
    });

    it("fast swipe-DOWN over an EMPTY compose does NOT call recallNext (#178 gate kept on recall-next)", async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue(""); // empty draft
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      flick(ta, 220, 300); // down: dy = +80
      expect(compose.recallNext).not.toHaveBeenCalled();
    });

    it("fast swipe-DOWN over a NON-empty compose calls recallNext (recall-next affordance preserved)", async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue("half-typed");
      try {
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i);
        flick(ta, 220, 300); // down: dy = +80
        expect(compose.recallNext).toHaveBeenCalled();
      } finally {
        vi.mocked(compose.getDraft).mockReturnValue("");
      }
    });
  });

  // issue 2356 — the swipe diag ring could not tell WHY a gesture went
  // unclaimed: a horizontal drag is refused for a live selection (#1205), for
  // a touchmove that never arrives, or for travel under the slop, and a tap
  // prints the same `END claimed=no dy=0` as all three. So TS and END now
  // carry the selection, END the x travel and how many touchmoves arrived.
  // Diagnostics only: gated on `cic_diag`, nothing is pushed without it.
  describe("issue 2356 — the swipe diag names why a drag went unclaimed", () => {
    const composerWith = async (draft: string): Promise<HTMLTextAreaElement> => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue(draft);
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      return screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    };

    afterEach(async () => {
      localStorage.removeItem(DIAG_FLAG_KEY);
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue("");
    });

    it("without cic_diag a swipe pushes nothing into the ring", async () => {
      localStorage.removeItem(DIAG_FLAG_KEY);
      const ta = await composerWith("hello world");
      ta.setSelectionRange(5, 5);
      const before = diagLog();
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      fireTouch(ta, "touchmove", { clientX: 160, clientY: 302 });
      fireTouch(ta, "touchend", { clientX: 160, clientY: 302 });
      // Same array: `diagPush` always builds a new one, so identity is the
      // proof that it never ran.
      expect(diagLog()).toBe(before);
    });

    it("with cic_diag, TS and END carry the selection, END the dx and the move count", async () => {
      localStorage.setItem(DIAG_FLAG_KEY, "1");
      const ta = await composerWith("hello world");
      ta.setSelectionRange(5, 5);
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      fireTouch(ta, "touchmove", { clientX: 130, clientY: 301 });
      fireTouch(ta, "touchmove", { clientX: 160, clientY: 302 });
      fireTouch(ta, "touchend", { clientX: 160, clientY: 302 });
      // Newest first: END, CLAIM, TS.
      const [end, , ts] = diagLog();
      expect(ts).toMatch(/^TS .* sel=5,5$/);
      expect(end).toMatch(/^END claimed=horizontal .* dx=60 moves=2 ms=\d+ sel=5,5$/);
    });

    it("an unclaimed drag over a live selection says so: the selection and the moves are in the line", async () => {
      localStorage.setItem(DIAG_FLAG_KEY, "1");
      const ta = await composerWith("hello world");
      ta.setSelectionRange(0, 5);
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      fireTouch(ta, "touchmove", { clientX: 160, clientY: 302 });
      fireTouch(ta, "touchend", { clientX: 160, clientY: 302 });
      const [end, ts] = diagLog();
      expect(ts).toMatch(/^TS .* sel=0,5$/);
      expect(end).toMatch(/^END claimed=no act=none .* dx=60 moves=1 ms=\d+ sel=0,5$/);
    });

    // A touch the platform takes away ends in `touchcancel`, never `touchend`.
    // For a one-finger touch, a TS with no END already said no touchend
    // arrived (the ring drops its OLDEST lines, so an END cannot scroll out
    // while its TS is shown); CANCEL tells a cancel apart from a touch that
    // got neither event.
    it("a cancelled touch says so: CANCEL with the claim, the travel and the moves, and no END", async () => {
      localStorage.setItem(DIAG_FLAG_KEY, "1");
      const ta = await composerWith("hello world");
      ta.setSelectionRange(5, 5);
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      fireTouch(ta, "touchmove", { clientX: 160, clientY: 302 });
      fireTouch(ta, "touchcancel", { clientX: 160, clientY: 302 });
      const [cancel, claim, ts] = diagLog();
      expect(ts).toMatch(/^TS /);
      expect(claim).toMatch(/^CLAIM horizontal /);
      expect(cancel).toMatch(/^CANCEL claimed=horizontal dy=2 st=0 dx=60 moves=1 sel=5,5$/);
    });

    it("a touch cancelled before any touchmove reads claimed=no and moves=0", async () => {
      localStorage.setItem(DIAG_FLAG_KEY, "1");
      const ta = await composerWith("hello world");
      ta.setSelectionRange(5, 5);
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      fireTouch(ta, "touchcancel", { clientX: 100, clientY: 300 });
      const [cancel, ts] = diagLog();
      expect(ts).toMatch(/^TS /);
      expect(cancel).toMatch(/^CANCEL claimed=no dy=0 st=0 dx=0 moves=0 sel=5,5$/);
    });

    it("without cic_diag a cancelled touch pushes nothing into the ring", async () => {
      localStorage.removeItem(DIAG_FLAG_KEY);
      const ta = await composerWith("hello world");
      const before = diagLog();
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      fireTouch(ta, "touchmove", { clientX: 160, clientY: 302 });
      fireTouch(ta, "touchcancel", { clientX: 160, clientY: 302 });
      expect(diagLog()).toBe(before);
    });

    // vjt's failing swipes over the typed text (iOS 18.7, 2026-11-06) read
    // `END claimed=no act=none dy=0 dx=0 moves=0`: the touchend came at the
    // touchstart's own point. `cx` says where on the text the finger landed
    // and `ms` when that touchend came, which is what the next ring needs to
    // place the swipe and to time the touchend against the drag.
    it("TS names where the finger landed: cx is measured from the left edge of the text", async () => {
      localStorage.setItem(DIAG_FLAG_KEY, "1");
      const ta = await composerWith("hello world");
      // The padding scales with the user's font size, so the line measures it
      // instead of assuming the default: 100 - 40 (box) - 7 (padding) = 53.
      ta.style.paddingLeft = "7px";
      vi.spyOn(ta, "getBoundingClientRect").mockReturnValue(new DOMRect(40, 280, 300, 42));
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      const [ts] = diagLog();
      expect(ts).toMatch(/^TS cx=53 y=300 /);
    });

    it("END carries touchend's timestamp minus touchstart's, also for a touch with no touchmove", async () => {
      localStorage.setItem(DIAG_FLAG_KEY, "1");
      const ta = await composerWith("hello world");
      ta.setSelectionRange(5, 5);
      fireTouchAt(ta, "touchstart", 1000, { clientX: 100, clientY: 300 });
      fireTouchAt(ta, "touchend", 1137, { clientX: 100, clientY: 300 });
      const [end] = diagLog();
      expect(end).toMatch(/^END claimed=no act=none dy=0 st=0 dx=0 moves=0 ms=137 sel=5,5$/);
    });
  });

  // #1205 — the call site of the #1205 gate: the DOM read that tells the pure
  // `claimAxis` whether a selection is live. The reported symptom is Android
  // selection handles that will not drag, and the mechanism is this listener's
  // unconditional `preventDefault` once the horizontal claim lands. What is
  // measured here is the CLAIM SIGNAL — `defaultPrevented` on the touchmove —
  // plus its product consequence (tab-complete). jsdom has no selection
  // handles and no native drag-to-select, so this proves the wiring and the
  // decision, NOT that a real handle moves; that half is device-only.
  describe("#1205 — a live selection hands the horizontal drag to the OS", () => {
    const dragRight = (ta: HTMLTextAreaElement): Event => {
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      const move = fireTouch(ta, "touchmove", { clientX: 160, clientY: 302 });
      fireTouch(ta, "touchend", { clientX: 160, clientY: 302 });
      return move;
    };

    const composerWith = async (draft: string): Promise<HTMLTextAreaElement> => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue(draft);
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      return screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    };

    afterEach(async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue("");
    });

    it("a horizontal drag over a SELECTED word is not claimed", async () => {
      const compose = await import("../lib/compose");
      const ta = await composerWith("hello world");
      ta.setSelectionRange(0, 5);
      // The pre-state the whole case rests on: an EMPTY textarea clamps any
      // range to 0,0 and the assertion below would pass for the wrong reason.
      expect(ta.selectionStart).not.toBe(ta.selectionEnd);
      const move = dragRight(ta);
      expect(move.defaultPrevented).toBe(false);
      expect(compose.tabComplete).not.toHaveBeenCalled();
    });

    it("the same drag with a COLLAPSED caret is still claimed for tab-complete", async () => {
      const compose = await import("../lib/compose");
      const ta = await composerWith("hello world");
      ta.setSelectionRange(5, 5);
      expect(ta.selectionStart).toBe(ta.selectionEnd);
      const move = dragRight(ta);
      expect(move.defaultPrevented).toBe(true);
      expect(compose.tabComplete).toHaveBeenCalled();
    });
  });

  // issue 2465 — iOS, keyboard open: a vertical swipe on a ONE-LINE draft
  // panned the whole app shell. ComposeBox only preventDefaults once
  // `claimAxis` claims, past the 8px slop, and the textarea is `pan-y`, so the
  // moves before the claim went to the browser — and with the draft fitting,
  // nothing inside could take them, so UIKit panned the visual viewport.
  //
  // What is measured is the contract the cure rests on: under the shell guard,
  // the FIRST touchmove — 2px, far under the slop, before any claim — is
  // cancelled on a draft that fits, and left alone where the textarea really
  // can scroll or a selection is live. jsdom has no UIScrollView: the felt
  // result is a device item (`feedback_playwright_webkit_not_ios_scroll`).
  describe("issue 2465 — under the shell guard, a short draft's FIRST move is cancelled", () => {
    let disposeGuard: () => void = () => {};

    const composerWith = async (draft: string): Promise<HTMLTextAreaElement> => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue(draft);
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      return screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    };

    // The draft's geometry, which jsdom never lays out: a fitting draft has
    // scrollHeight === clientHeight, an overflowing one has more. And the
    // overflow Blink and WebKit COMPUTE for a textarea (`auto`, pinned on both
    // engines by issue2465's e2e), which jsdom does not compute at all.
    const sized = (ta: HTMLTextAreaElement, clientH: number, scrollH: number): void => {
      ta.style.overflowY = "auto";
      Object.defineProperty(ta, "scrollHeight", { value: scrollH, configurable: true });
      Object.defineProperty(ta, "clientHeight", { value: clientH, configurable: true });
    };

    // touchstart, then ONE touchmove 2px up: under DRAG_SLOP_PX, so nothing
    // has claimed. Returns that first move.
    const firstMove = (ta: HTMLTextAreaElement): Event => {
      fireTouch(ta, "touchstart", { clientX: 100, clientY: 300 });
      return fireTouch(ta, "touchmove", { clientX: 100, clientY: 298 });
    };

    beforeEach(() => {
      disposeGuard = installShellTouchGuard();
    });

    afterEach(async () => {
      disposeGuard();
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue("");
    });

    it("a one-line draft that FITS: the first move is cancelled, before any claim", async () => {
      const ta = await composerWith("hello");
      sized(ta, 40, 40);
      expect(firstMove(ta).defaultPrevented).toBe(true);
    });

    it("the same move WITHOUT the guard is not cancelled — the compose alone leaves it, which was the bug", async () => {
      disposeGuard();
      const ta = await composerWith("hello");
      sized(ta, 40, 40);
      expect(firstMove(ta).defaultPrevented).toBe(false);
    });

    it("a draft that OVERFLOWS keeps its native scroll: the first move is left alone", async () => {
      const ta = await composerWith("a long draft that wraps well past one row");
      sized(ta, 40, 200);
      expect(firstMove(ta).defaultPrevented).toBe(false);
    });

    it("a LIVE selection in a fitting draft keeps the move — it may be a handle drag (#1205)", async () => {
      const ta = await composerWith("hello world");
      sized(ta, 40, 40);
      ta.setSelectionRange(0, 5);
      expect(ta.selectionStart).not.toBe(ta.selectionEnd);
      expect(firstMove(ta).defaultPrevented).toBe(false);
    });
  });

  it("error from submit renders an alert banner", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.submit).mockResolvedValue({ error: "unknown command: /whois" });
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i);
    fireEvent.keyDown(ta, { key: "Enter" });
    await screen.findByRole("alert");
    expect(screen.getByRole("alert")).toHaveTextContent(/unknown command/i);
  });

  it("'empty' error from submit does NOT render the alert banner", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.submit).mockResolvedValue({ error: "empty" });
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i);
    fireEvent.keyDown(ta, { key: "Enter" });
    // Wait a tick for the async submit to settle.
    await new Promise((r) => setTimeout(r, 0));
    expect(screen.queryByRole("alert")).toBeNull();
  });

  // ----------------------------------------------------------------
  // #356 — compose-box feedback seam: green NOTICE (success/list output,
  // auto-dismiss, role=status) vs red ERROR (sticky, role=alert).
  //
  // A `result.ok: string` (the already-built /notify + /hilight
  // confirmation output — compose.ts) now surfaces inline as a green
  // notice that self-clears after ~3s so the operator need not type a
  // command or send a message to dismiss it. Errors stay sticky (you
  // must read them). `result.ok: true` is still a SILENT success.
  // ----------------------------------------------------------------
  describe("#356 — success/notice feedback seam", () => {
    it("a string result.ok renders a GREEN notice with role=status (not alert)", async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.submit).mockResolvedValue({ ok: "notify: watching gigi" });
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      fireEvent.keyDown(ta, { key: "Enter" });
      const notice = await screen.findByText(/watching gigi/i);
      expect(notice).toHaveClass("compose-box-notice");
      expect(notice.getAttribute("role")).toBe("status");
      // It is NOT an alert (that role is reserved for sticky errors).
      expect(screen.queryByRole("alert")).toBeNull();
    });

    it("the green notice AUTO-DISMISSES after the timeout", async () => {
      vi.useFakeTimers();
      try {
        const compose = await import("../lib/compose");
        vi.mocked(compose.submit).mockResolvedValue({ ok: "highlight (1): foo" });
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i);
        fireEvent.keyDown(ta, { key: "Enter" });
        // Flush the submit promise + reactive DOM commit.
        await vi.advanceTimersByTimeAsync(0);
        expect(screen.getByText(/highlight \(1\): foo/i)).toBeInTheDocument();
        // Advance past the auto-dismiss window: the notice clears itself
        // with no further user action.
        await vi.advanceTimersByTimeAsync(3000);
        expect(screen.queryByText(/highlight \(1\): foo/i)).toBeNull();
      } finally {
        vi.useRealTimers();
      }
    });

    it("an ERROR is STICKY — role=alert, survives the auto-dismiss window", async () => {
      vi.useFakeTimers();
      try {
        const compose = await import("../lib/compose");
        vi.mocked(compose.submit).mockResolvedValue({ error: "/notify: network not found" });
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i);
        fireEvent.keyDown(ta, { key: "Enter" });
        await vi.advanceTimersByTimeAsync(0);
        const alert = screen.getByRole("alert");
        expect(alert).toHaveClass("compose-box-error");
        expect(alert).toHaveTextContent(/network not found/i);
        // Errors never self-clear: still there long after the notice timeout.
        await vi.advanceTimersByTimeAsync(10_000);
        expect(screen.getByRole("alert")).toHaveTextContent(/network not found/i);
      } finally {
        vi.useRealTimers();
      }
    });

    it("typing clears a shown notice (input dismisses feedback)", async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.submit).mockResolvedValue({ ok: "notify: watching gigi" });
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      fireEvent.keyDown(ta, { key: "Enter" });
      await screen.findByText(/watching gigi/i);
      fireEvent.input(ta, { target: { value: "x" } });
      expect(screen.queryByText(/watching gigi/i)).toBeNull();
    });

    it("a silent success (ok: true) renders NO feedback element", async () => {
      const compose = await import("../lib/compose");
      vi.mocked(compose.submit).mockResolvedValue({ ok: true });
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      fireEvent.keyDown(ta, { key: "Enter" });
      await new Promise((r) => setTimeout(r, 0));
      expect(screen.queryByRole("status")).toBeNull();
      expect(screen.queryByRole("alert")).toBeNull();
    });
  });

  // #1226 — the away seam. `/away` and its un-away twin were silent: the
  // "away" case in compose.ts returns `{ok: true}`, a SILENT success, so the
  // 💤 sidebar badge was the only cue — and it is off-screen on a phone.
  //
  // These tests drive the REAL `awayStatus` store and never go through
  // `submit()`, because that IS the production path: the seam is fed by the
  // server echo (`away_confirmed` → `setAwayState`, emitted only on the
  // upstream 305/306 numerics), so an auto-away on WS drop and a toggle from
  // another device arrive by exactly this route, with no compose action
  // behind them. Distinct network slugs per test: the store is a module
  // singleton and this file does not reset modules between cases.
  describe("#1226 — away / un-away feedback seam", () => {
    const flush = () => new Promise((r) => setTimeout(r, 0));

    it("a flip to AWAY renders a green notice, with no submit involved", async () => {
      render(() => <ComposeBox networkSlug="net1226a" channelName="#a" />);
      await flush();
      expect(screen.queryByRole("status")).toBeNull();
      setAwayState("net1226a", true);
      const notice = await screen.findByText(/you are marked as away/i);
      expect(notice).toHaveClass("compose-box-notice");
      expect(notice.getAttribute("role")).toBe("status");
      expect(screen.queryByRole("alert")).toBeNull();
      expect(vi.mocked(compose_.submit)).not.toHaveBeenCalled();
    });

    it("a flip back to PRESENT renders the un-away notice", async () => {
      setAwayState("net1226b", true);
      render(() => <ComposeBox networkSlug="net1226b" channelName="#a" />);
      await flush();
      setAwayState("net1226b", false);
      const notice = await screen.findByText(/you are no longer away/i);
      expect(notice).toHaveClass("compose-box-notice");
      expect(notice.getAttribute("role")).toBe("status");
    });

    it("mounting into an ALREADY-away network is silent — state is not news", async () => {
      setAwayState("net1226c", true);
      render(() => <ComposeBox networkSlug="net1226c" channelName="#a" />);
      await flush();
      expect(screen.queryByRole("status")).toBeNull();
    });

    it("switching the window to an away network is silent — no flip on it", async () => {
      setAwayState("net1226e", true);
      const [slug, setSlug] = createSignal("net1226d");
      render(() => <ComposeBox networkSlug={slug()} channelName="#a" />);
      await flush();
      setSlug("net1226e");
      await flush();
      expect(screen.queryByRole("status")).toBeNull();
    });

    it("a sticky error is NOT displaced by an away flip", async () => {
      vi.mocked(compose_.submit).mockResolvedValue({ error: "/notify: network not found" });
      render(() => <ComposeBox networkSlug="net1226f" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      fireEvent.keyDown(ta, { key: "Enter" });
      await screen.findByRole("alert");
      setAwayState("net1226f", true);
      await flush();
      // The error the operator must read survives; the away change is lost
      // here on purpose (the 💤 badge stays the state surface).
      expect(screen.getByRole("alert")).toHaveTextContent(/network not found/i);
      expect(screen.queryByText(/you are marked as away/i)).toBeNull();
    });
  });

  it("textarea retains focus after a successful submit", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.submit).mockResolvedValue({ ok: true });
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    ta.focus();
    expect(document.activeElement).toBe(ta);
    fireEvent.keyDown(ta, { key: "Enter" });
    // Wait for the async submit to settle.
    await new Promise((r) => setTimeout(r, 0));
    expect(document.activeElement).toBe(ta);
  });

  it("textarea has no `disabled` attribute (regression guard for focus loss)", () => {
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    expect(ta.hasAttribute("disabled")).toBe(false);
  });

  // #737 — while a paced drain owns this window's draft the textarea goes
  // read-only, so the operator SEES the refusal instead of watching their
  // keystrokes get overwritten on the next acked line.
  it("#737 — textarea is readOnly (never disabled) while the window is draining", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.isDraining).mockReturnValue(true);
    try {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
      expect(ta.readOnly).toBe(true);
      // `disabled` would blur it and collapse the on-screen keyboard — the
      // focus steal #59 exists to prevent. readOnly keeps focus and caret.
      expect(ta.hasAttribute("disabled")).toBe(false);
    } finally {
      vi.mocked(compose.isDraining).mockReturnValue(false);
    }
  });

  it("#737 — textarea is writable when no drain owns the window", () => {
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    expect(ta.readOnly).toBe(false);
  });

  // #904 — one in flight plus one queued is the whole depth. The THIRD
  // message is refused where the operator can see it: the textarea goes
  // read-only, the same visible refusal #737 uses, rather than accepting
  // keystrokes that Enter would then silently eat.
  it("#904 — textarea goes readOnly when the one-deep queue is full", () => {
    setMockQueueFull(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    expect(ta.readOnly).toBe(true);
    expect(ta.getAttribute("aria-busy")).toBe("true");
    // Never `disabled`: that blurs the textarea and collapses the on-screen
    // keyboard (#59).
    expect(ta.hasAttribute("disabled")).toBe(false);
  });

  it("#904 — textarea stays writable while ONE send is in flight", () => {
    setMockSending(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    // The whole point of the queue: compose the next one while this one flies.
    expect(ta.readOnly).toBe(false);
  });

  // #904 — the guard that used to swallow this Enter was ComposeBox's own
  // `sending()`. A second Enter during a slow send did nothing at all; the
  // typed line then died in the end-of-submit clear. It must reach the store,
  // which is the only thing that knows whether the queue has room.
  it("#904 — a second Enter during an in-flight send reaches the store", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.getDraft).mockReturnValue("hello");
    let pending = 0;
    vi.mocked(compose.submit).mockImplementation(() => {
      pending += 1;
      setMockSending(true);
      return new Promise<{ ok: true }>(() => {});
    });
    try {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i);
      fireEvent.keyDown(ta, { key: "Enter" });
      await waitFor(() => expect(pending).toBe(1));
      fireEvent.keyDown(ta, { key: "Enter" });
      await waitFor(() => expect(pending).toBe(2));
    } finally {
      vi.mocked(compose.getDraft).mockReturnValue("");
      vi.mocked(compose.submit).mockReset();
    }
  });

  // #177 removed the custom on-screen IRC keyboard. The compose textarea no
  // longer carries `inputmode="none"` (which used to suppress the native
  // keyboard so the custom widget could own input) — the NATIVE keyboard is
  // now the sole input path and must always be raiseable.
  it("compose textarea never sets inputmode (native keyboard is the only input)", () => {
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    expect(ta.getAttribute("inputmode")).toBeNull();
  });

  // CP15 B5: greyed-state visual when window state is failed/kicked/parked.
  // The form root gets `.compose-box-greyed`; an inline "(not joined)"
  // label sits beneath the textarea. Compose stays functional — the
  // operator can still type `/join` / `/part`. The visual cue tells
  // them their typing won't reach the channel without a re-join.
  it("renders .compose-box-greyed when state=failed", () => {
    mockWindowState = { "freenode #a": "failed" };
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const form = document.querySelector(".compose-box");
    expect(form?.classList.contains("compose-box-greyed")).toBe(true);
  });

  it("renders .compose-box-greyed when state=kicked", () => {
    mockWindowState = { "freenode #a": "kicked" };
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const form = document.querySelector(".compose-box");
    expect(form?.classList.contains("compose-box-greyed")).toBe(true);
  });

  it("renders .compose-box-greyed when state=parked", () => {
    mockWindowState = { "freenode #a": "parked" };
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const form = document.querySelector(".compose-box");
    expect(form?.classList.contains("compose-box-greyed")).toBe(true);
  });

  it("renders the '(not joined)' label when state=failed", () => {
    mockWindowState = { "freenode #a": "failed" };
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    expect(screen.getByText(/\(not joined\)/i)).toBeInTheDocument();
  });

  it("does NOT render .compose-box-greyed when state=joined", () => {
    mockWindowState = { "freenode #a": "joined" };
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const form = document.querySelector(".compose-box");
    expect(form?.classList.contains("compose-box-greyed")).toBe(false);
    expect(screen.queryByText(/\(not joined\)/i)).toBeNull();
  });

  it("does NOT render .compose-box-greyed when state=pending", () => {
    // Pending = JOIN in flight. Compose stays normal; the operator
    // typed JOIN and is awaiting the upstream echo.
    mockWindowState = { "freenode #a": "pending" };
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const form = document.querySelector(".compose-box");
    expect(form?.classList.contains("compose-box-greyed")).toBe(false);
    expect(screen.queryByText(/\(not joined\)/i)).toBeNull();
  });

  it("does NOT render .compose-box-greyed for query windows (no state entry)", () => {
    // Query windows (DMs) have no window-state entry — they're always
    // "live" (no JOIN gate). Absence of the entry must not grey the
    // compose box, otherwise every DM looks broken.
    mockWindowState = {};
    render(() => <ComposeBox networkSlug="freenode" channelName="vjt" />);
    const form = document.querySelector(".compose-box");
    expect(form?.classList.contains("compose-box-greyed")).toBe(false);
    expect(screen.queryByText(/\(not joined\)/i)).toBeNull();
  });

  it("compose textarea remains functional when greyed (operator can still type /join)", () => {
    mockWindowState = { "freenode #a": "failed" };
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
    expect(ta.hasAttribute("disabled")).toBe(false);
  });

  // CP19 T32 parked-window — per-network derivation overlay. Mirrors
  // the Sidebar derivation: when the network's credential
  // `connection_state ∈ {parked, failed}`, the compose box is greyed
  // regardless of the per-window state. Stops a parked network's
  // selected channel from looking ready-to-send.
  describe("CP19 T32 — per-network parked/failed derivation overlay", () => {
    it("renders .compose-box-greyed when network is parked, even if window state is joined", () => {
      mockNetworkConnectionState = { freenode: "parked" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(true);
      expect(screen.queryByText(/\(not joined\)/i)).not.toBeNull();
    });

    it("renders .compose-box-greyed when network is failed, even with no window state entry", () => {
      mockNetworkConnectionState = { freenode: "failed" };
      mockWindowState = {};
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(true);
    });

    it("does NOT render .compose-box-greyed when network is connected and window is joined", () => {
      mockNetworkConnectionState = { freenode: "connected" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(false);
    });

    it("greyed when network is connected but per-window state is failed (existing rule preserved)", () => {
      mockNetworkConnectionState = { freenode: "connected" };
      mockWindowState = { "freenode #a": "failed" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(true);
    });

    it("greyed query window when network is parked (DMs cascade too)", () => {
      mockNetworkConnectionState = { freenode: "parked" };
      mockWindowState = {};
      render(() => <ComposeBox networkSlug="freenode" channelName="vjt" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(true);
    });

    // issue 2222 — the same derivation, for a VISITOR. This component narrowed
    // on `kind === "user"` on the premise that a visitor has no credential row
    // to park or fail; #211 phase 6 retired it on BOTH sides of the wire. The
    // server says so in as many words: "visitors park/reconnect a network
    // through it — visitors carry a real connection_state now"
    // (`NetworksController` moduledoc), and its PATCH door has no subject
    // branch. cic was the only layer still narrowing.
    //
    // 🔴 THIS COMPONENT'S RULE IS NOT THE SIDEBAR'S and does not become it.
    // Here it is `hasNoLiveSession` (lib/networkSession.ts), true for parked
    // and failed; the Sidebar's `NETWORK_GREYED_STATES` record is true for
    // failed alone, because a parked network leaves the sidebar entirely and
    // has no header left to grey (issue 1985). Those two were already different on the SAME kind before
    // this change. vjt's ruling uniforms the SUBJECT, not two rules that were
    // distinct for a reason.
    it("a PARKED VISITOR network greys the compose box, same as a user's (issue 2222)", () => {
      mockNetworkKind = { freenode: "visitor" };
      mockNetworkConnectionState = { freenode: "parked" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(true);
      expect(screen.queryByText(/\(not joined\)/i)).not.toBeNull();
    });

    it("a FAILED VISITOR network greys the compose box, same as a user's (issue 2222)", () => {
      mockNetworkKind = { freenode: "visitor" };
      mockNetworkConnectionState = { freenode: "failed" };
      mockWindowState = {};
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(true);
    });

    it("a CONNECTED VISITOR network does NOT grey the compose box (issue 2222)", () => {
      // The negative. Vacuous pre-fix — the narrow answered `null` to
      // everything visitor-shaped — and load-bearing only next to the
      // positives; the mutation that gives it weight is generalising the set
      // to "any non-connected state", which turns the `failing` twins red.
      mockNetworkKind = { freenode: "visitor" };
      mockNetworkConnectionState = { freenode: "connected" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(false);
    });

    // #1675 keeps `failing` out of the set on BOTH kinds: the network is
    // retrying on its own, and greying would disable the compose box on every
    // network that blinks. Neither arm existed here before issue 2222 — this
    // component had no `failing` case at all, so nothing guarded the rule its
    // own set comment states.
    it("a FAILING USER network does NOT grey the compose box (#1675)", () => {
      mockNetworkConnectionState = { freenode: "failing" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(false);
    });

    it("a FAILING VISITOR network does NOT grey the compose box (#1675 holds for both kinds)", () => {
      mockNetworkKind = { freenode: "visitor" };
      mockNetworkConnectionState = { freenode: "failing" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(false);
    });
  });

  // #1331 — the way OUT of the state the seam above renders. The greyed
  // compose is where the operator MEETS a parked network (selection.ts only
  // redirects to Home on the transition, so a cold load or a walk back into
  // the window lands here with no exit), and the reconnect chip lived only
  // on HomePane. The action is gated on the NETWORK cause, not on `greyed()`:
  // a kicked or failed WINDOW under a live network has nothing to reconnect.
  describe("#1331 — inline reconnect in the greyed seam", () => {
    it("offers Reconnect when the network is parked", () => {
      mockNetworkConnectionState = { freenode: "parked" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.getByRole("button", { name: /reconnect freenode/i })).toBeInTheDocument();
    });

    it("offers Reconnect when the network is failed", () => {
      mockNetworkConnectionState = { freenode: "failed" };
      mockWindowState = {};
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.getByRole("button", { name: /reconnect freenode/i })).toBeInTheDocument();
    });

    it("offers Reconnect to a VISITOR on a parked network (issue 2222)", () => {
      // The chip rides `networkGreyedState()`, so the narrow withheld it from
      // visitors too. It is not a new affordance for them and it is not a
      // button that 403s: `HomePane`'s `DisconnectedRow` already renders the
      // SAME chip for a visitor today (its rows come from the /me envelope,
      // which carries no `kind` to narrow on), and the server's PATCH
      // `connection_state` door is subject-agnostic by #211 phase 6 ruling D.
      // What this fixes is the INCONSISTENCY: the way out existed on one
      // surface and not on the other.
      mockNetworkKind = { freenode: "visitor" };
      mockNetworkConnectionState = { freenode: "parked" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.getByRole("button", { name: /reconnect freenode/i })).toBeInTheDocument();
    });

    it("does NOT offer Reconnect for a KICKED window on a live network", () => {
      mockNetworkConnectionState = { freenode: "connected" };
      mockWindowState = { "freenode #a": "kicked" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box");
      expect(form?.classList.contains("compose-box-greyed")).toBe(true);
      expect(screen.queryByRole("button", { name: /reconnect/i })).toBeNull();
    });

    it("does NOT offer Reconnect when nothing is greyed", () => {
      mockNetworkConnectionState = { freenode: "connected" };
      mockWindowState = { "freenode #a": "joined" };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.queryByRole("button", { name: /reconnect/i })).toBeNull();
    });

    it("clicking it issues the unpark PATCH for THIS network", async () => {
      setToken("tok-1331");
      mockNetworkConnectionState = { freenode: "parked" };
      mockWindowState = {};
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      fireEvent.click(screen.getByRole("button", { name: /reconnect freenode/i }));
      await waitFor(() =>
        expect(mockPatchNetwork).toHaveBeenCalledWith("tok-1331", "freenode", {
          connection_state: "connected",
        }),
      );
    });

    it("surfaces a rejected reconnect in the existing error seam", async () => {
      setToken("tok-1331");
      mockPatchNetwork.mockRejectedValueOnce(new Error("boom"));
      mockNetworkConnectionState = { freenode: "failed" };
      mockWindowState = {};
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      fireEvent.click(screen.getByRole("button", { name: /reconnect freenode/i }));
      await waitFor(() => expect(document.querySelector(".compose-box-error")).not.toBeNull());
    });
  });

  // ----------------------------------------------------------------
  // Images cluster I-2 — file picker + camera capture + drag-drop +
  // clipboard paste + inline progress + TTL dropdown.
  //
  // The privacy-modal flow + auto-send + per-host localStorage live in
  // uploadOrchestrator (mocked at module level above). ComposeBox
  // is the trigger surface — its job is to hand File objects to
  // `triggerUpload(...)` and render whatever `uploadState(key)` returns.
  // ----------------------------------------------------------------
  describe("image upload — trigger surfaces + progress UI", () => {
    const sampleImage = (): File =>
      new File([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], "screenshot.png", {
        type: "image/png",
      });

    // Uploads cluster Task 7 — drop/paste accept ANY categorized MIME
    // (image/video/document); only category-less MIMEs are filtered.
    const sampleVideo = (): File =>
      new File([new Uint8Array(16)], "clip.mp4", { type: "video/mp4" });

    const sampleDocument = (): File =>
      new File(["%PDF-1.4"], "notes.pdf", { type: "application/pdf" });

    const sampleUnknownType = (): File =>
      new File([new Uint8Array(4)], "setup.exe", { type: "application/x-msdownload" });

    // jsdom 29 ships neither DataTransfer nor a constructible
    // ClipboardEvent that accepts a clipboardData option. Synthesise
    // both by hand: a minimal DataTransferLike object + a plain
    // Event with `clipboardData` slapped on (the real cic handlers
    // reach for `e.dataTransfer.files[0]` and
    // `e.clipboardData.items`, so a structural fake is enough).
    type DataTransferLike = {
      files: File[];
      items: Array<{ kind: string; type: string; getAsFile: () => File | null }>;
      types: string[];
      getData: (type: string) => string;
    };

    const makeDataTransfer = (file: File | null = null, textData = ""): DataTransferLike => {
      const items: DataTransferLike["items"] = [];
      const types: string[] = [];
      if (file !== null) {
        items.push({ kind: "file", type: file.type, getAsFile: () => file });
      }
      if (textData !== "") {
        items.push({ kind: "string", type: "text/plain", getAsFile: () => null });
        types.push("text/plain");
      }
      // #80 — the real DataTransfer exposes getData; the paste handler reads
      // the plain-text payload for the multi-line flood guard, so the fake
      // must supply it too (a file paste never reaches getData, a text paste
      // does).
      return {
        files: file !== null ? [file] : [],
        items,
        types,
        getData: (t: string) => (t === "text" || t === "text/plain" ? textData : ""),
      };
    };

    const makeMultiDataTransfer = (files: File[]): DataTransferLike => ({
      files,
      items: files.map((f) => ({ kind: "file", type: f.type, getAsFile: () => f })),
      types: [],
      getData: () => "",
    });

    it("renders a file-picker button (paperclip icon)", () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const btn = screen.getByRole("button", { name: /upload file/i });
      expect(btn).toBeInTheDocument();
    });

    // issue 2512 — an encrypted query sends text only: the upload host is
    // not end-to-end encrypted (the door refuses it too, uploadOrchestrator).
    it("offers no file picker in an encrypted query", () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="$e2e:Bob" />);
      expect(screen.queryByRole("button", { name: /upload file/i })).toBeNull();
      expect(document.querySelector("input[type='file'][data-file-picker]")).toBeNull();
      expect(screen.getByRole("textbox", { name: "compose message" })).toBeInTheDocument();
    });

    it("renders a hidden file input that accepts ALL the host's MIME categories", () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const input = document.querySelector(
        "input[type='file'][data-file-picker]",
      ) as HTMLInputElement | null;
      expect(input).not.toBeNull();
      // Task 7: accept spans every category the active host takes —
      // image + video + document, not image-only.
      const accept = input?.getAttribute("accept") ?? "";
      expect(accept).toMatch(/image\/png/);
      expect(accept).toMatch(/video\/mp4/);
      expect(accept).toMatch(/application\/pdf/);
    });

    it("clicking the file-picker button triggers the hidden input", () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const input = document.querySelector(
        "input[type='file'][data-file-picker]",
      ) as HTMLInputElement;
      const clickSpy = vi.spyOn(input, "click");
      const btn = screen.getByRole("button", { name: /upload file/i });
      fireEvent.click(btn);
      expect(clickSpy).toHaveBeenCalled();
    });

    // issue 2467 — on iOS the file panel takes the keyboard without blurring
    // the compose, and keepKeyboard releases the focus on the click that opens
    // it. The spy test above pins that the paperclip goes through
    // `pickerInput.click()`; this one runs the real listener through the real
    // paperclip, so the release is shown on the compose itself.
    it("iOS: tapping the paperclip with the compose focused leaves the compose unfocused — 2467", () => {
      const ua = vi
        .spyOn(navigator, "userAgent", "get")
        .mockReturnValue(
          "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
        );
      try {
        installKeyboardPreserve();
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByRole("textbox", { name: /compose message/i });
        ta.focus();
        expect(document.activeElement).toBe(ta);
        fireEvent.click(screen.getByRole("button", { name: /upload file/i }));
        expect(document.activeElement).not.toBe(ta);
      } finally {
        ua.mockRestore();
      }
    });

    it("does not render a separate mobile-camera input — iOS Safari's picker exposes 'Take Photo' on the single image button", () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const input = document.querySelector(
        "input[type='file'][data-camera-picker]",
      ) as HTMLInputElement | null;
      expect(input).toBeNull();
    });

    // #1883 — the picker hands its files to `triggerUploads`, which is where
    // the confirm now lives (vjt's ruling, 2026-08-31, reversing #1884's
    // picker-only `pickerUpload`). So what this file can assert is the WIRING
    // and only the wiring: the orchestrator is mocked here, so no dialog opens
    // and none should be expected. The guard's own behaviour — that nothing
    // reaches the host before Send — is `uploadOrchestrator.test.ts`'s job,
    // where the real pipeline and a real test host exist to prove it.
    const pickFile = (file: File): void => {
      const input = document.querySelector(
        "input[type='file'][data-file-picker]",
      ) as HTMLInputElement;
      Object.defineProperty(input, "files", { value: [file], configurable: true });
      fireEvent.change(input);
    };

    it("hands the picked file to triggerUploads with slug + channel — #1883", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const file = sampleImage();

      pickFile(file);

      expect(orch.triggerUploads).toHaveBeenCalledWith(expect.any(String), "freenode", "#a", [
        file,
      ]);
    });

    it("does NOT pre-filter the pick by category — the iOS .m4r rescue — #1883", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      // iOS labels a .m4r ringtone octet-stream, which `categoryOf` rejects.
      // Only `normalizeUploadFile` inside the orchestrator rescues it, so the
      // picker must reach `triggerUploads` directly and never `dropUpload`.
      const ringtone = new File([new Uint8Array(8)], "ring.m4r", {
        type: "application/octet-stream",
      });

      pickFile(ringtone);

      expect(orch.triggerUploads).toHaveBeenCalledWith(expect.any(String), "freenode", "#a", [
        ringtone,
      ]);
    });

    // The Cancel case moved to `uploadOrchestrator.test.ts`. It cannot be
    // asserted here any more and must not be faked: the orchestrator is mocked
    // in this file, so `triggerUploads` opens no dialog and "not called after
    // Cancel" would pass against a build with no gate at all.

    // #351 — the compose form is NO LONGER a drop target. Drag-drop was
    // hoisted to the whole message pane (`DropUploadZone`, wrapping
    // ScrollbackPane + ComposeBox in Shell); a form-level handler would
    // double-fire the upload on a compose-area drop and strand the pane
    // overlay. Regression guard: a drop on `.compose-box` does nothing here.
    // Drop coverage now lives in dropUpload.test.ts (filtering),
    // DropUploadZone.test.tsx (guard/overlay/depth/drop→upload), and the
    // whole-pane e2e (uploads4-pane-drop). Paste (below) stays on the form.
    it("#351 — the compose form is NOT a drop target (drop hoisted to the pane)", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const form = document.querySelector(".compose-box") as HTMLFormElement;

      fireEvent.drop(form, { dataTransfer: makeDataTransfer(sampleImage()) });

      expect(orch.triggerUploads).not.toHaveBeenCalled();
    });

    it("pasting an image file calls triggerUpload + does NOT modify textarea", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      const compose = await import("../lib/compose");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const file = sampleImage();
      const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(pasteEvent, "clipboardData", {
        value: makeDataTransfer(file),
        configurable: true,
      });
      ta.dispatchEvent(pasteEvent);

      expect(orch.triggerUploads).toHaveBeenCalledWith(
        expect.any(String),
        "freenode",
        "#a",
        [file],
        // #1883 — dropUpload forwards the displacement slot; a paste
        // supplies none (the gesture is repeatable). Only the OS share
        // target passes a handler here.
        undefined,
      );
      // Textarea content stays untouched (paste event was prevented).
      expect(compose.setDraft).not.toHaveBeenCalled();
    });

    it("pasting plain text does NOT trigger upload + leaves textarea paste behavior alone", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(pasteEvent, "clipboardData", {
        value: makeDataTransfer(null, "hello pasted text"),
        configurable: true,
      });
      ta.dispatchEvent(pasteEvent);

      expect(orch.triggerUploads).not.toHaveBeenCalled();
    });

    it("pasting a video file calls triggerUpload (Task 7 — paste accepts all categories)", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const file = sampleVideo();
      const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(pasteEvent, "clipboardData", {
        value: makeDataTransfer(file),
        configurable: true,
      });
      ta.dispatchEvent(pasteEvent);

      expect(orch.triggerUploads).toHaveBeenCalledWith(
        expect.any(String),
        "freenode",
        "#a",
        [file],
        // #1883 — dropUpload forwards the displacement slot; a paste
        // supplies none (the gesture is repeatable). Only the OS share
        // target passes a handler here.
        undefined,
      );
    });

    it("pasting a document file calls triggerUpload (Task 7 — paste accepts all categories)", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const file = sampleDocument();
      const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(pasteEvent, "clipboardData", {
        value: makeDataTransfer(file),
        configurable: true,
      });
      ta.dispatchEvent(pasteEvent);

      expect(orch.triggerUploads).toHaveBeenCalledWith(
        expect.any(String),
        "freenode",
        "#a",
        [file],
        // #1883 — dropUpload forwards the displacement slot; a paste
        // supplies none (the gesture is repeatable). Only the OS share
        // target passes a handler here.
        undefined,
      );
    });

    it("pasting a category-less MIME file is ignored — triggerUpload NOT called", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(pasteEvent, "clipboardData", {
        value: makeDataTransfer(sampleUnknownType()),
        configurable: true,
      });
      ta.dispatchEvent(pasteEvent);

      expect(orch.triggerUploads).not.toHaveBeenCalled();
    });

    it("pasting multiple files uploads ALL of them (filtered to uploadable) — #118", async () => {
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
      const a = sampleImage();
      const b = sampleDocument();
      const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(pasteEvent, "clipboardData", {
        value: makeMultiDataTransfer([a, b]),
        configurable: true,
      });
      ta.dispatchEvent(pasteEvent);
      expect(orch.triggerUploads).toHaveBeenCalledWith(
        expect.any(String),
        "freenode",
        "#a",
        [a, b],
        // #1883 — dropUpload forwards the displacement slot; a paste supplies
        // none (the gesture is repeatable). Only the OS share target passes one.
        undefined,
      );
    });

    it("the picker input allows multiple selection — #118", () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const input = document.querySelector(
        "input[type='file'][data-file-picker]",
      ) as HTMLInputElement;
      expect(input.multiple).toBe(true);
    });

    it("renders an (i/N) counter when a batch of >1 is in flight — #118", () => {
      mockUploadStateValue = { filename: "a.png", loaded: 0, total: 100 };
      mockUploadBatchValue = { index: 1, total: 3 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.getByText("(1/3)")).toBeInTheDocument();
    });

    it("does NOT render a counter for a single-file upload (total 1) — #118", () => {
      mockUploadStateValue = { filename: "a.png", loaded: 0, total: 100 };
      mockUploadBatchValue = { index: 1, total: 1 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.queryByText("(1/1)")).not.toBeInTheDocument();
    });

    it("renders the inline progress row when uploadState is non-null", () => {
      mockUploadStateValue = { filename: "screenshot.png", loaded: 512, total: 2048 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.getByText(/screenshot\.png/i)).toBeInTheDocument();
      // Wrapper is a polite live region (role="status") — NOT
      // role="progressbar", whose Children Presentational=true would
      // flatten the filename/phase/cancel out of the a11y tree. The
      // native <progress> inside self-announces the bar semantics.
      const wrapper = document.querySelector(".compose-box-upload-progress");
      expect(wrapper).not.toBeNull();
      expect(wrapper?.getAttribute("role")).toBe("status");
      expect(wrapper?.querySelector("progress")).not.toBeNull();
    });

    it("transcoding phase renders the 'processing video…' label (Task 7)", () => {
      mockUploadStateValue = {
        filename: "clip.mp4",
        loaded: 0.4,
        total: 1,
        phase: "transcoding",
      };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const label = document.querySelector(".compose-box-upload-phase");
      expect(label).not.toBeNull();
      expect(label?.textContent).toMatch(/processing video/i);
    });

    it("uploading phase does NOT render the transcoding label", () => {
      mockUploadStateValue = {
        filename: "clip.mp4",
        loaded: 512,
        total: 2048,
        phase: "uploading",
      };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(document.querySelector(".compose-box-upload-phase")).toBeNull();
    });

    it("clicking cancel on a progress row calls cancelUpload", async () => {
      mockUploadStateValue = { filename: "screenshot.png", loaded: 512, total: 2048 };
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const cancelBtn = screen.getByRole("button", { name: /cancel/i });
      fireEvent.click(cancelBtn);
      expect(orch.cancelUpload).toHaveBeenCalledWith(expect.any(String));
    });

    it("renders error UI + retry/dismiss when uploadState has an error", async () => {
      mockUploadStateValue = {
        filename: "screenshot.png",
        loaded: 0,
        total: 0,
        error: "Upload failed — network error.",
      };
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.getByText(/network error/i)).toBeInTheDocument();

      fireEvent.click(screen.getByRole("button", { name: /retry/i }));
      expect(orch.retryUpload).toHaveBeenCalled();

      fireEvent.click(screen.getByRole("button", { name: /dismiss/i }));
      expect(orch.dismissUpload).toHaveBeenCalled();
    });

    it("compose textarea remains editable while upload is in flight", () => {
      mockUploadStateValue = { filename: "screenshot.png", loaded: 100, total: 500 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
      expect(ta.hasAttribute("disabled")).toBe(false);
    });

    // UX-4 bucket M (2026-05-19) — TTL select moved to SettingsDrawer.
    // ComposeBox no longer renders ANY select inside the form; this
    // regression-guard ensures it stays out so a future re-add (under
    // any data-attr / class name) would fail loudly.
    it("does NOT render any <select> inside the compose form (TTL moved to SettingsDrawer in bucket M)", () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const select = document.querySelector(".compose-box select");
      expect(select).toBeNull();
    });
  });

  // ----------------------------------------------------------------
  // #80 — multi-line paste flood guard.
  //
  // A multi-line paste into the compose box becomes one PRIVMSG per line
  // on submit (compose.ts → messageLines.ts), so a big pasted block can
  // flood a channel. Above a small line threshold the paste is intercepted
  // (preventDefault) and a confirm dialog is opened BEFORE the text lands;
  // Cancel drops it (the safe default), Paste inserts it. At/below the
  // threshold + single-line pastes stay frictionless (native paste). The
  // guard reuses the store-driven confirm dialog (lib/confirmDialog) — no
  // new modal — so these assert on the REAL confirmRequest store, driving
  // accept/dismiss just like ConfirmModal.test.tsx.
  //
  // jsdom has no constructible ClipboardEvent-with-clipboardData, so we
  // dispatch a plain paste Event with a structural clipboardData bearing
  // `getData` (the real DataTransfer API) — the same faking pattern the
  // file-upload paste tests use for `.items`.
  // ----------------------------------------------------------------
  describe("#80 — multi-line paste flood guard", () => {
    const makeTextPaste = (text: string): Event => {
      const ev = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(ev, "clipboardData", {
        value: {
          items: [{ kind: "string", type: "text/plain", getAsFile: () => null }],
          types: ["text/plain"],
          getData: (t: string) => (t === "text" || t === "text/plain" ? text : ""),
        },
        configurable: true,
      });
      return ev;
    };

    const FOUR_LINES = "uno\ndue\ntre\nquattro";

    it("a multi-line paste over the threshold opens the confirm dialog, prevents native paste, and does NOT yet mutate the draft", async () => {
      const compose = await import("../lib/compose");
      const orch = await import("../lib/uploadOrchestrator");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const paste = makeTextPaste(FOUR_LINES);
      ta.dispatchEvent(paste);

      // Native paste suppressed + confirm dialog opened.
      expect(paste.defaultPrevented).toBe(true);
      expect(confirmRequest()).not.toBeNull();
      // Text has NOT landed yet — the draft is untouched until confirm.
      expect(compose.setDraft).not.toHaveBeenCalled();
      // A text paste is not an upload.
      expect(orch.triggerUploads).not.toHaveBeenCalled();
    });

    it("the dialog copy interpolates the line count + channel and uses the 'Paste' affirmative label", async () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
      ta.dispatchEvent(makeTextPaste(FOUR_LINES));

      const req = confirmRequest();
      expect(req).not.toBeNull();
      expect(req?.title).toContain("4");
      expect(req?.body).toContain("4");
      expect(req?.body).toContain("#a");
      expect(req?.confirmLabel).toBe("Paste");
    });

    // #816 — the dialog must declare how many MESSAGES the paste becomes, not
    // how many lines it occupies. The two differ whenever a blank line is in
    // play, and only the message count is a promise the send path keeps.
    it("#816 — the count quoted is MESSAGES, so blank interior lines are not counted", async () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
      // Four lines as typed, two of them blank → two messages on the wire.
      ta.dispatchEvent(makeTextPaste("uno\n\n   \ndue"));

      const req = confirmRequest();
      expect(req).not.toBeNull();
      expect(req?.title).toContain("2");
      expect(req?.body).toContain("2");
      expect(req?.title).not.toContain("4");
      expect(req?.body).toMatch(/messages/i);
    });

    it("confirming (Paste) inserts the pasted text into the compose draft", async () => {
      const compose = await import("../lib/compose");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
      ta.dispatchEvent(makeTextPaste(FOUR_LINES));

      // Fire the affirmative action via the real store verb.
      acceptConfirm();

      // Into an empty draft the pasted block lands verbatim (caret at 0).
      expect(compose.setDraft).toHaveBeenCalledWith(expect.any(String), FOUR_LINES);
      // Dialog closed after confirm.
      expect(confirmRequest()).toBeNull();
    });

    it("confirming (Paste) splices at the caret, replacing the selection (mirrors native paste)", async () => {
      const compose = await import("../lib/compose");
      // Non-empty draft with a mid-string selection: the controlled textarea
      // renders "hello world"; selecting "llo wo" (2..8) and pasting must keep
      // "he" + <paste> + "rld" — proving the splice honours BOTH sides + the
      // replaced range, not just the empty-draft/caret-0 collapse.
      vi.mocked(compose.getDraft).mockReturnValue("hello world");
      try {
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
        ta.setSelectionRange(2, 8);
        ta.dispatchEvent(makeTextPaste(FOUR_LINES));
        acceptConfirm();
        expect(compose.setDraft).toHaveBeenCalledWith(expect.any(String), `he${FOUR_LINES}rld`);
      } finally {
        vi.mocked(compose.getDraft).mockReturnValue("");
      }
    });

    it("cancelling (dismiss) leaves the compose draft untouched", async () => {
      const compose = await import("../lib/compose");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
      ta.dispatchEvent(makeTextPaste(FOUR_LINES));

      // Cancel / backdrop / Esc all resolve to dismissConfirm — the safe
      // default that never fires the carried action.
      dismissConfirm();

      expect(compose.setDraft).not.toHaveBeenCalled();
      expect(confirmRequest()).toBeNull();
    });

    // #816 — the pre-existing 3-line carve-out is GONE. Any paste that
    // becomes more than one message confirms, because every one of them is a
    // burst the operator did not explicitly compose.
    it("#816 — a 2-line paste opens the dialog (the old 3-line carve-out is gone)", async () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const paste = makeTextPaste("uno\ndue");
      ta.dispatchEvent(paste);

      expect(paste.defaultPrevented).toBe(true);
      expect(confirmRequest()?.title).toContain("2");
    });

    // #816 (vjt's ruling, 2026-08-06) — the .txt upload is a CHOICE, not a
    // punishment. Before the ruling it appeared only ABOVE the hard cap, i.e.
    // only once the operator had already been refused; the ruling makes it an
    // alternative offered on every guarded paste. An operator who sees "4
    // separate messages" and thinks better of it can send one link instead,
    // without first having to hit a ceiling.
    describe("#816 — the .txt door under the cap", () => {
      it("the under-cap confirm carries the .txt upload as an alternative", async () => {
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
        ta.dispatchEvent(makeTextPaste(FOUR_LINES));

        const req = confirmRequest();
        expect(req).not.toBeNull();
        // Both doors are open: paste the burst, or send it as a file.
        expect(req?.confirmLabel).toBe("Paste");
        expect(req?.alternative?.label).toBe("Upload as .txt");
      });

      it("choosing it uploads the paste as text/plain and never touches the draft", async () => {
        const compose = await import("../lib/compose");
        const orch = await import("../lib/uploadOrchestrator");
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
        ta.dispatchEvent(makeTextPaste(FOUR_LINES));

        chooseAlternative();

        expect(orch.triggerUploads).toHaveBeenCalledTimes(1);
        const files = vi.mocked(orch.triggerUploads).mock.calls[0]?.[3] as File[];
        expect(files).toHaveLength(1);
        // #1256 — the File declares the encoding it is built with.
        expect(files[0]?.type).toBe("text/plain; charset=utf-8");
        // The bytes are the paste itself — an upload that dropped or mangled
        // the text would still satisfy "a file was uploaded".
        await expect(files[0]?.text()).resolves.toBe(FOUR_LINES);
        // Picking the file door means the burst never enters the composer.
        expect(compose.setDraft).not.toHaveBeenCalled();
        expect(confirmRequest()).toBeNull();
      });

      it("the affirmative still pastes — the alternative does not displace it", async () => {
        const compose = await import("../lib/compose");
        const orch = await import("../lib/uploadOrchestrator");
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
        ta.dispatchEvent(makeTextPaste(FOUR_LINES));

        acceptConfirm();

        expect(compose.setDraft).toHaveBeenCalledWith(expect.any(String), FOUR_LINES);
        expect(orch.triggerUploads).not.toHaveBeenCalled();
      });
    });

    // #816 — above the hard cap the paste does not land in the box at all.
    // The operator gets two doors instead: upload the block as a file and
    // post the link (the same shape as the 📸 image path — `text/plain` is
    // already an accepted `document` MIME, so this reuses the upload verb
    // rather than inventing a service), or cancel. Never a bare refusal.
    describe("#816 — over the hard cap", () => {
      const OVER_CAP = Array.from({ length: 6 }, (_, i) => `riga ${i}`).join("\n");

      it("offers the .txt upload as the affirmative — the paste door is gone", async () => {
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
        const paste = makeTextPaste(OVER_CAP);
        ta.dispatchEvent(paste);

        expect(paste.defaultPrevented).toBe(true);
        const req = confirmRequest();
        expect(req).not.toBeNull();
        // Same label as the under-cap alternative: it is the same door, and
        // two spellings would read as two different actions.
        expect(req?.confirmLabel).toBe("Upload as .txt");
        // Above the cap the paste door is GONE — there is no alternative to
        // offer beside it, because uploading IS the affirmative here.
        expect(req?.alternative).toBeNull();
        // The copy has to carry BOTH numbers: what they pasted and where the
        // ceiling is. "Too many" without the limit leaves them guessing.
        expect(req?.body).toContain("6");
        expect(req?.body).toContain("5");
      });

      it("confirming uploads the block as a text file and never touches the draft", async () => {
        const compose = await import("../lib/compose");
        const orch = await import("../lib/uploadOrchestrator");
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
        ta.dispatchEvent(makeTextPaste(OVER_CAP));

        acceptConfirm();

        expect(orch.triggerUploads).toHaveBeenCalledTimes(1);
        const files = vi.mocked(orch.triggerUploads).mock.calls[0]?.[3] as File[];
        expect(files).toHaveLength(1);
        // #1256 — the File declares the encoding it is built with.
        expect(files[0]?.type).toBe("text/plain; charset=utf-8");
        // The bytes are the paste itself — an upload that dropped or mangled
        // the text would still satisfy "a file was uploaded".
        await expect(files[0]?.text()).resolves.toBe(OVER_CAP);
        // The whole point of this arm: the burst never enters the composer.
        expect(compose.setDraft).not.toHaveBeenCalled();
      });

      it("cancelling neither uploads nor pastes", async () => {
        const compose = await import("../lib/compose");
        const orch = await import("../lib/uploadOrchestrator");
        render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
        const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;
        ta.dispatchEvent(makeTextPaste(OVER_CAP));
        // Pin WHICH dialog was dismissed — without this the case passes
        // against a build that never grew the over-cap arm at all.
        expect(confirmRequest()?.confirmLabel).toBe("Upload as .txt");

        dismissConfirm();

        expect(orch.triggerUploads).not.toHaveBeenCalled();
        expect(compose.setDraft).not.toHaveBeenCalled();
      });
    });

    it("#816 — a one-message paste with a trailing newline stays frictionless", async () => {
      // The commonest copy artifact must not start costing a dialog.
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const paste = makeTextPaste("just one pasted line\n");
      ta.dispatchEvent(paste);

      expect(paste.defaultPrevented).toBe(false);
      expect(confirmRequest()).toBeNull();
    });

    it("a single-line paste is frictionless (no dialog, native paste proceeds)", async () => {
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      const ta = screen.getByPlaceholderText(/message #a/i) as HTMLTextAreaElement;

      const paste = makeTextPaste("just one pasted line");
      ta.dispatchEvent(paste);

      expect(paste.defaultPrevented).toBe(false);
      expect(confirmRequest()).toBeNull();
    });
  });
  // ----------------------------------------------------------------
  // #1108 — tell the operator, BEFORE sending, that the draft no longer
  // fits one IRC frame. Two surfaces: an amber third state on the #356
  // feedback seam, and a byte countdown above the box for the last ten
  // bytes of the frame.
  // ----------------------------------------------------------------
  describe("#1108 — frame budget warning + byte countdown", () => {
    it("renders the amber seam line, polite, when the draft will split", async () => {
      mockFramePreview = { messages: 2, remainingBytes: null };
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue("a very long draft");
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

      const warning = screen.getByText(/will send as 2 separate messages/i);
      expect(warning).toHaveClass("compose-box-warning");
      expect(warning.getAttribute("role")).toBe("status");
      // An error is the assertive severity; a split is not one.
      expect(screen.queryByRole("alert")).toBeNull();
    });

    it("states the message count and NOTHING about characters", () => {
      // vjt, on the copy: "magari no senza (xx) chars nel seam, distrae
      // troppo". The seam says what will happen, the countdown does the
      // arithmetic.
      mockFramePreview = { messages: 4, remainingBytes: null };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

      const warning = screen.getByText(/separate messages/i);
      expect(warning.textContent).toBe("your message will send as 4 separate messages");
    });

    it("shows no seam line while the draft still fits one frame", () => {
      mockFramePreview = { messages: 1, remainingBytes: 200 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.queryByText(/separate messages/i)).toBeNull();
    });

    it("an ERROR outranks the split warning on the shared seam line", async () => {
      // Declared precedence: the seam is ONE line and an error is the more
      // urgent thing to read. This is not hypothetical — a paced send that
      // fails puts its residue BACK in the draft (#666), so a long residue
      // and a sticky error are live together by construction.
      mockFramePreview = { messages: 3, remainingBytes: null };
      const compose = await import("../lib/compose");
      vi.mocked(compose.submit).mockResolvedValue({ error: "send failed" });
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      fireEvent.keyDown(screen.getByPlaceholderText(/message #a/i), { key: "Enter" });

      const alert = await screen.findByRole("alert");
      expect(alert).toHaveTextContent(/send failed/i);
      expect(screen.queryByText(/separate messages/i)).toBeNull();
    });

    it("counts down the last ten bytes of the frame", () => {
      mockFramePreview = { messages: 1, remainingBytes: 3 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.getByTestId("compose-frame-countdown")).toHaveTextContent("-3");
    });

    it("shows a 0 at the exact edge — the last byte that still fits", () => {
      // Not a gap: at zero the draft is still ONE message, so the seam
      // warning is not up yet and this is the only thing on screen.
      mockFramePreview = { messages: 1, remainingBytes: 0 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.getByTestId("compose-frame-countdown")).toHaveTextContent("0");
      expect(screen.queryByText(/separate messages/i)).toBeNull();
    });

    it("stays hidden while there is more than ten bytes of room", () => {
      mockFramePreview = { messages: 1, remainingBytes: 11 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.queryByTestId("compose-frame-countdown")).toBeNull();
    });

    it("budgets against THIS window's target, counted in bytes", async () => {
      // The wiring nothing else witnesses: base minus the target's own UTF-8
      // length. "#caffè" is 6 characters and 7 bytes, so a view that reached
      // for `.length` would hand the preview one byte too many — and every
      // number the operator reads would be off by it.
      const compose = await import("../lib/compose");
      vi.mocked(compose.getDraft).mockReturnValue("ciao");
      mockFrameBudgetBase = 400;
      render(() => <ComposeBox networkSlug="freenode" channelName="#caffè" />);

      expect(compose.draftFramePreview).toHaveBeenCalledWith("freenode", "#caffè", "ciao", 393);
    });

    it("is silent about a decision it cannot make — no budget, no affordance", () => {
      // No live session has published a budget for this network. cic does
      // NOT guess one (the #246 reserve is not the client's to compute), so
      // both surfaces stay dark rather than warn from an invented number.
      mockFrameBudgetBase = null;
      // A preview that WOULD warn, so the only thing keeping the seam dark
      // is the missing budget — not an empty preview the mock handed back.
      mockFramePreview = { messages: 5, remainingBytes: 2 };
      render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
      expect(screen.queryByTestId("compose-frame-countdown")).toBeNull();
      expect(screen.queryByText(/separate messages/i)).toBeNull();
    });
  });
});

// issue 2584 — the `/` menu's behaviour is pinned against the REAL compose
// store in ComposeBoxCommandMenu.test.tsx; what needs THIS file's mocked store
// is the refusal: a composer locked by a paced drain (#737) or a full send
// queue (#904) is readOnly, and offers nothing to put in it.
describe("ComposeBox — the `/` menu and a refusing composer (issue 2584)", () => {
  // `vi.clearAllMocks()` keeps a `mockReturnValue`: put back the defaults.
  afterEach(async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.getDraft).mockReturnValue("");
    vi.mocked(compose.isDraining).mockReturnValue(false);
  });

  const menuEntries = () => screen.queryAllByRole("option").map((el) => el.textContent);

  it("offers commands for a lone `/` in a writable composer", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.getDraft).mockReturnValue("/");
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    expect(menuEntries()).toEqual(["/join", "/msg", "/me", "/query", "/whois"]);
  });

  it("offers nothing while a paced drain owns the draft", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.getDraft).mockReturnValue("/");
    vi.mocked(compose.isDraining).mockReturnValue(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    expect(menuEntries()).toEqual([]);
  });

  it("offers nothing while the send queue is full", async () => {
    const compose = await import("../lib/compose");
    vi.mocked(compose.getDraft).mockReturnValue("/");
    setMockQueueFull(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    expect(menuEntries()).toEqual([]);
  });
});

// issue 2611 — vjt's ruling on the issue (2026-11-11) rejected the second
// button: the microphone TAKES THE SEND BUTTON'S PLACE while the box is
// empty, and it exists only where on-device recognition is usable. These pin
// that shape — and the two things the ruling is easy to get wrong about: the
// send button is not gone, it is the empty box that is not a send, and the
// listening control is stop-and-send, with a glyph that says so.
describe("ComposeBox — the microphone takes the send slot on an empty box", () => {
  const sendButton = () => screen.queryByRole("button", { name: /send message/i });
  const mic = () => screen.queryByTestId("compose-mic");

  const setMockDictation = (available: boolean | null): void => {
    setMockDictationAvailable(available);
  };

  afterEach(() => {
    setMockDictationAvailable(false);
    setMockDictating(false);
    // The draft and the pump are driven per-case here (a live draft is the
    // point of the last two): put them back, or a red leaves `getDraft`
    // answering the case's own value and turns the next ones red too.
    vi.mocked(compose_.getDraft).mockReturnValue("");
    vi.mocked(compose_.setDraft).mockReset();
    vi.mocked(compose_.submit).mockReset();
  });

  it("no microphone, and the send button, when the engine cannot dictate on device", () => {
    setMockDictation(false);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    expect(mic()).toBeNull();
    expect(sendButton()).not.toBeNull();
  });

  // An unanswered engine is not a yes: until `available()` has answered, the
  // empty box keeps its send button.
  it("no microphone while the engine has not answered yet", () => {
    setMockDictation(null);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    expect(mic()).toBeNull();
    expect(sendButton()).not.toBeNull();
  });

  // The regression that took a whole e2e shard down: mounting a compose box
  // asked the engine (`available()`/`install()`) inside the render/mount path,
  // and in headless Chromium that crashed the renderer. The mount only ARMS
  // the question now; the first gesture asks it (voiceDictation.test.ts).
  it("mounting only arms the question, and never asks it inline", () => {
    setMockDictation(null);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    expect(mockCheckDictation).not.toHaveBeenCalled();
    expect(mockProbeDictation).toHaveBeenCalledTimes(1);
  });

  it("on an EMPTY box with dictation usable, the microphone is the only control", () => {
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    expect(mic()).not.toBeNull();
    expect(sendButton()).toBeNull();
    expect(mic()?.getAttribute("aria-label")).toBe("dictate");
    expect(mic()?.querySelector("[data-testid='compose-mic-glyph']")).not.toBeNull();
  });

  it("with text in the box the send button is back, unchanged and named", async () => {
    // The slot reads the draft through `getDraft`, which the default mock
    // answers with a constant: a constant is not reactive, so the `Show` would
    // never re-evaluate and this case would pin nothing. A live draft, as the
    // store is in production.
    const [draft, setDraft] = createSignal("");
    vi.mocked(compose_.getDraft).mockImplementation(() => draft());
    vi.mocked(compose_.setDraft).mockImplementation((_key: string, text: string) => setDraft(text));
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    fireEvent.input(screen.getByLabelText("compose message"), { target: { value: "hi" } });

    await waitFor(() => expect(sendButton()).not.toBeNull());
    expect(sendButton()?.getAttribute("aria-label")).toBe("send message");
    expect(sendButton()?.querySelector("[data-testid='compose-send-glyph']")).not.toBeNull();
    expect(mic()).toBeNull();
  });

  it("a press on the microphone starts dictation and sends nothing", async () => {
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    fireEvent.click(mic() as HTMLElement);

    // The press now pays for the model first (`ensureDictationModel`), so the
    // session starts a microtask later, not inside the handler.
    await waitFor(() => expect(mockStartDictation).toHaveBeenCalledTimes(1));
    expect(compose_.submit).not.toHaveBeenCalled();
  });

  it("the send button sends and starts no dictation", async () => {
    const [draft, setDraft] = createSignal("");
    vi.mocked(compose_.getDraft).mockImplementation(() => draft());
    vi.mocked(compose_.setDraft).mockImplementation((_key: string, text: string) => setDraft(text));
    vi.mocked(compose_.submit).mockResolvedValue({ ok: true });
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    fireEvent.input(screen.getByLabelText("compose message"), { target: { value: "hi" } });
    await waitFor(() => expect(sendButton()).not.toBeNull());

    // The #925 contract, which is what a real tap is: the send rides
    // `pointerup`, and jsdom's all-zero rect would read as "released outside".
    const button = sendButton() as HTMLElement;
    Object.defineProperty(button, "getBoundingClientRect", {
      configurable: true,
      value: () => ({ left: 300, right: 344, top: 500, bottom: 544, width: 44, height: 44 }),
    });
    const at = (type: string): MouseEvent => {
      const e = new MouseEvent(type, {
        bubbles: true,
        cancelable: true,
        clientX: 322,
        clientY: 522,
      });
      Object.defineProperty(e, "pointerId", { value: 1 });
      return e;
    };
    button.dispatchEvent(at("pointerdown"));
    button.dispatchEvent(at("pointerup"));

    // Both halves: the name says it sends, and the tap is the microphone's
    // slot — so the test must show it is the send that happened.
    expect(compose_.submit).toHaveBeenCalledTimes(1);
    expect(mockStartDictation).not.toHaveBeenCalled();
  });

  // The review's other MAJOR: a dictated segment used to be APPENDED to the
  // draft and the whole thing submitted — a half-typed line went out
  // unfinished, and a half-typed COMMAND ran with the dictated words as its
  // arguments. The segment is its own message, and the draft is untouched.
  it("a dictated segment is its own message and leaves the draft alone", async () => {
    const [draft, setDraft] = createSignal("");
    vi.mocked(compose_.getDraft).mockImplementation(() => draft());
    vi.mocked(compose_.setDraft).mockImplementation((_key: string, text: string) => setDraft(text));
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    // The press STARTS the session, so it has to land while `dictating()` is
    // still false: a press on a running session is the stop.
    fireEvent.click(mic() as HTMLElement);
    // The press pays for the model first, so the session starts a microtask
    // later; the handler it hands us is what a segment arrives on.
    await waitFor(() => expect(mockStartDictation).toHaveBeenCalledTimes(1));
    const send = (mockStartDictation.mock.calls.at(-1) as unknown as [(t: string) => void])[0];
    setMockDictating(true);
    fireEvent.input(screen.getByLabelText("compose message"), { target: { value: "/part" } });

    send("🔊 ciao a tutti");

    expect(compose_.sendText).toHaveBeenCalledWith(
      channelKey("freenode", "#a"),
      "freenode",
      "#a",
      "🔊 ciao a tutti",
    );
    expect(compose_.getDraft(channelKey("freenode", "#a"))).toBe("/part");
    expect(compose_.submit).not.toHaveBeenCalled();
  });

  // The review's BLOCKER: the compose box is ONE component whose props follow
  // the selection, so a window switch does not remount it. A session started
  // in a private query went on recording, and every segment was sent to
  // whatever window the operator opened next.
  it("a window switch mid-dictation stops the session, and its words go nowhere", async () => {
    setMockDictation(true);
    const [channel, setChannel] = createSignal("#a");
    render(() => <ComposeBox networkSlug="freenode" channelName={channel()} />);

    // Start first (a press while `dictating()` is true is the stop), then let
    // the session be running: the switch is what the effect has to catch.
    fireEvent.click(mic() as HTMLElement);
    // The press pays for the model first: the session starts a microtask later.
    await waitFor(() => expect(mockStartDictation).toHaveBeenCalledTimes(1));
    const send = (mockStartDictation.mock.calls.at(-1) as unknown as [(t: string) => void])[0];
    setMockDictating(true);

    setChannel("#b");
    await waitFor(() => expect(mockStopDictation).toHaveBeenCalledTimes(1));

    // A segment the engine had already handed over reaches nobody.
    send("🔊 parole private");
    expect(compose_.sendText).not.toHaveBeenCalled();
  });

  // vjt's ruling (c): while dictating the control is stop-and-send, and it is
  // not the same glyph — the same microphone in red still reads as "start".
  it("while listening the control is stop-and-send, with its own glyph", () => {
    setMockDictation(true);
    setMockDictating(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    const control = mic();
    expect(control?.getAttribute("aria-label")).toBe("stop dictating and send");
    expect(control?.getAttribute("aria-pressed")).toBe("true");
    expect(control?.querySelector("[data-testid='compose-mic-stop-glyph']")).not.toBeNull();
    expect(control?.querySelector("[data-testid='compose-mic-glyph']")).toBeNull();

    fireEvent.click(control as HTMLElement);
    expect(mockStopDictation).toHaveBeenCalledTimes(1);
    expect(mockStartDictation).not.toHaveBeenCalled();
  });

  // The delta-2 review's MAJOR B: ruling (c) held only on an empty box. While
  // listening, typing one character made the slot swap the stop control for
  // the send button, and the only ways back were to send the line or delete it.
  it("while listening, typing keeps the stop control", () => {
    const [draft, setDraft] = createSignal("");
    vi.mocked(compose_.getDraft).mockImplementation(() => draft());
    vi.mocked(compose_.setDraft).mockImplementation((_key: string, text: string) => setDraft(text));
    setMockDictation(true);
    setMockDictating(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    fireEvent.input(screen.getByLabelText("compose message"), { target: { value: "x" } });

    expect(draft()).toBe("x");
    expect(mic()?.getAttribute("aria-label")).toBe("stop dictating and send");
    expect(sendButton()).toBeNull();
  });

  // The delta-2 review's MAJOR D: the send button leaves the DOM inside its own
  // activation — the send empties the draft synchronously, the slot swaps to
  // the microphone before the handler returns, and the compat `mousedown` and
  // `click` a real tap still owes land on the microphone. #1059's invariant is
  // what that breaks: the focus-keep cancel must still run, and the click that
  // belongs to the send must not start a dictation nobody asked for.
  it("after a send that empties the box, the compat mousedown and click land on the microphone and do nothing", () => {
    const [draft, setDraft] = createSignal("hi");
    vi.mocked(compose_.getDraft).mockImplementation(() => draft());
    vi.mocked(compose_.submit).mockImplementation(async () => {
      // The production pump takes the text out at the head of `submit`, before
      // its first await: an async body runs synchronously up to that await.
      setDraft("");
      return { ok: true };
    });
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const send = screen.getByRole("button", { name: /send message/i });
    Object.defineProperty(send, "getBoundingClientRect", {
      configurable: true,
      value: () => ({ left: 300, right: 344, top: 500, bottom: 544, width: 44, height: 44 }),
    });
    const at = (type: string): MouseEvent => {
      const e = new MouseEvent(type, {
        bubbles: true,
        cancelable: true,
        clientX: 322,
        clientY: 522,
      });
      Object.defineProperty(e, "pointerId", { value: 1 });
      return e;
    };

    send.dispatchEvent(at("pointerdown"));
    send.dispatchEvent(at("pointerup"));

    // The send went out and the slot swapped under the finger…
    expect(compose_.submit).toHaveBeenCalledTimes(1);
    expect(sendButton()).toBeNull();
    const control = mic();
    expect(control).not.toBeNull();

    // …and the events a real tap still owes are harmless on the new control.
    const md = new MouseEvent("mousedown", { bubbles: true, cancelable: true });
    control?.dispatchEvent(md);
    expect(md.defaultPrevented).toBe(true);

    const click = new MouseEvent("click", { bubbles: true, cancelable: true, detail: 1 });
    control?.dispatchEvent(click);
    expect(click.defaultPrevented).toBe(true);
    expect(mockStartDictation).not.toHaveBeenCalled();
  });

  // The delta-3 review's MINOR: the microphone's pointer path was a hand-rolled
  // copy of `createPointerSend`, and NOTHING exercised it — every case above
  // presses with `fireEvent.click`, whose `detail` is 0, so they all take the
  // keyboard branch. A tap is how the feature is used on a phone.
  const tapOn = (el: HTMLElement, opts: { id?: number; upInside?: boolean } = {}): void => {
    const rect = { left: 300, right: 344, top: 500, bottom: 544, width: 44, height: 44 };
    Object.defineProperty(el, "getBoundingClientRect", { configurable: true, value: () => rect });
    const at = (type: string, x: number): MouseEvent => {
      const e = new MouseEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: 522 });
      Object.defineProperty(e, "pointerId", { value: opts.id ?? 1 });
      return e;
    };
    el.dispatchEvent(at("pointerdown", 322));
    el.dispatchEvent(at("pointerup", opts.upInside === false ? 900 : 322));
  };

  it("a TAP on the microphone starts dictation once, and the compat click adds nothing", async () => {
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);
    const control = mic() as HTMLElement;

    tapOn(control);
    // The press pays for the model first: the session starts a microtask later.
    await waitFor(() => expect(mockStartDictation).toHaveBeenCalledTimes(1));

    // The pointer-generated click the browser sends after the tap: it belongs
    // to the press `pointerup` already answered.
    const click = new MouseEvent("click", { bubbles: true, cancelable: true, detail: 1 });
    control.dispatchEvent(click);
    expect(click.defaultPrevented).toBe(true);
    expect(mockStartDictation).toHaveBeenCalledTimes(1);
  });

  it("a tap that comes up OUTSIDE the microphone does nothing", () => {
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    tapOn(mic() as HTMLElement, { upInside: false });

    expect(mockStartDictation).not.toHaveBeenCalled();
  });

  it("a pointerup that belongs to another pointer does nothing", () => {
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    tapOn(mic() as HTMLElement, { id: 2 });

    expect(mockStartDictation).not.toHaveBeenCalled();
  });

  // The delta-3 review's D-SPIN: with dictation available the microphone took
  // the slot on an empty box, so the #241 spinner could never show — the one
  // piece of feedback that a line is on its way was unreachable exactly while
  // the operator was waiting for it.
  it("an in-flight send keeps the send button, and its spinner, on an empty box", () => {
    setMockDictation(true);
    setMockSending(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    expect(sendButton()).not.toBeNull();
    expect(sendButton()?.querySelector("[data-testid='compose-send-spinner']")).not.toBeNull();
    expect(mic()).toBeNull();
  });

  // The delta-3 review's D-FOCUS: a keyboard activation (Enter/Space on the
  // `type="submit"` button) submits the form, the send empties the draft, the
  // slot swaps, and the focused button goes with it — `activeElement` lands on
  // `<body>` and the next keystroke goes nowhere.
  it("a keyboard send hands the caret back to the field the slot took the button from", async () => {
    const [draft, setDraft] = createSignal("hi");
    vi.mocked(compose_.getDraft).mockImplementation(() => draft());
    vi.mocked(compose_.submit).mockImplementation(async () => {
      setDraft("");
      return { ok: true };
    });
    setMockDictation(true);
    render(() => <ComposeBox networkSlug="freenode" channelName="#a" />);

    const send = sendButton() as HTMLElement;
    send.focus();
    expect(document.activeElement).toBe(send);

    // Enter/Space on a submit button: the form's default action is the send.
    fireEvent.submit(send.closest("form") as HTMLFormElement);

    await waitFor(() =>
      expect(document.activeElement).toBe(screen.getByLabelText("compose message")),
    );
  });
});
