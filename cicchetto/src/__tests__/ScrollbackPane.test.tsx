import { render, screen, waitFor, within } from "@solidjs/testing-library";
import { batch, createSignal, Match, Switch } from "solid-js";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ScrollbackMessage, WhoisBundle } from "../lib/api";
import { activeAudio, closeAudio } from "../lib/audioPlayer";
// #1156 — the REAL compose store: the swipe's whole outcome is what lands in
// the draft, and a mock here would assert that the pane called something.
import { getDraft, setDraft } from "../lib/compose";
// #1765 — the REAL nonce the `»N` verb bumps. Not mocked: what this file
// pins is that the pane ANSWERS it with the bar's own gesture, and a mock
// would leave the wiring untested on both sides.
import { requestJumpToUnread } from "../lib/jumpToUnreadCommand";
import { closeMediaViewer, mediaViewerState } from "../lib/mediaViewer";
// issue 2693 — the REAL message-menu store: the pane is the opener, and what
// the ban-row tests assert IS the target it opened the menu with.
import { closeMessageMenu, messageMenu } from "../lib/messageMenu";
import {
  popOverlay,
  pushOverlay,
  __resetForTest as resetOverlayLock,
} from "../lib/overlayScrollLock";
// issue 2803 — the REAL seam: what the store would be told is the assertion.
import { readerRow } from "../lib/readerRow";
// #981 — the REAL shared signal the pane publishes its read-at-the-tail
// answer into (the badge derivation in selection.ts reads it). Not mocked:
// the pane is its only writer and what these tests assert IS the write.
import { readingAtTailKey } from "../lib/readingAtTail";
// #230 — the mocked `loadMore` (see vi.mock("../lib/scrollback")) so the
// wheel-up-on-underfill trigger can be asserted directly.
import { loadMore, loadNewer } from "../lib/scrollback";
// #1156 — the shared point-carrying touch helper (the #230 block below has its
// own clientY-only one, scoped to that describe).
import { fireTouch as fireTouchPoint } from "./helpers/touchEvents";

// Review fix (2026-06-11): same-host NON-media links delegate plain
// clicks to the shared iOS-standalone escape handler. The handler's
// escaping branch calls window.location.assign (unforgeable AND
// unimplemented in jsdom), so the boundary is mocked; decision logic
// is pinned in platform.test.ts, this file pins the WIRING. Everything
// else from lib/platform stays real.
const mockMaybeEscapePwaClick = vi.fn((e: MouseEvent, _href: string): boolean => {
  e.preventDefault();
  return true;
});
vi.mock("../lib/platform", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../lib/platform")>();
  return {
    ...actual,
    maybeEscapePwaClick: (e: MouseEvent, href: string) => mockMaybeEscapePwaClick(e, href),
  };
});

// C5.0 — JOIN-self auto-focus-switch: mock selection so we can assert
// setSelectedChannel is called when own nick's JOIN event shows up.
const mockSetSelectedChannel = vi.fn();
const mockSetCursorIfAdvances = vi.fn();
vi.mock("../lib/selection", () => ({
  setSelectedChannel: (ch: unknown) => mockSetSelectedChannel(ch),
  selectedChannel: () => null,
  setCursorIfAdvances: (slug: unknown, channel: unknown, id: unknown) =>
    mockSetCursorIfAdvances(slug, channel, id),
  applySeedEnvelope: vi.fn(),
}));

// Mock the store boundary, not the REST/WS plumbing — ScrollbackPane is
// a pure projection of `scrollbackByChannel` + `networks.user` (for the
// mention matcher). The store itself is exercised in scrollback.test.ts.
//
// The scrollback signal is a REAL Solid signal (S51) — earlier shape
// used a plain `vi.fn()` getter, which meant tests could only seed the
// value BEFORE render. The auto-scroll-on-new-message UX
// (`createEffect(on(() => messages()?.length, …))` inside
// ScrollbackPane) needs the accessor to be reactive so updates
// mid-render flow through Solid's dependency tracker. A plain-fn mock
// pinned only "what does the initial render look like," not the
// reactive contract — a refactor that broke reactivity would have
// stayed green.

const [scrollback, setScrollback] = createSignal<Record<string, ScrollbackMessage[]>>({});
const [userNick, setUserNick] = createSignal<string | null>(null);
// UX-4 bucket K — `isDocumentVisible` is a Solid signal in the real
// module; tests drive false↔true transitions via this seam so the
// `scrollToActivation` visibility-trigger effect fires deterministically.
const [docVisible, setDocVisible] = createSignal<boolean>(true);

vi.mock("../lib/documentVisibility", () => ({
  isDocumentVisible: () => docVisible(),
}));

// Send-relatch (2026-06-09): `lastOwnSend` is a signal in the real
// module set by `sendMessage` to the channel-key of THIS device's own
// send. ScrollbackPane reads it to hide the frozen marker on a focused
// send. Signal-backed stand-in mirrors the reactive contract;
// `pushOwnSend` is the test verb that fires a send.
// `equals: false` mirrors production — `lastOwnSend` is an EVENT signal,
// so a repeat send to the SAME channel must still notify (Object.is dedup
// would otherwise drop it and the marker wouldn't re-hide).
const [ownSend, setOwnSend] = createSignal<string | null>(null, { equals: false });
const pushOwnSend = (key: string) => setOwnSend(key);
// #580 — the submit-time send signal (published SYNCHRONOUSLY before the POST
// in production). ScrollbackPane reads it to snap to the bottom + reset the
// follow-state the instant enter is pressed, independent of the network. The
// divider re-latch stays on `lastOwnSend` (post-resolve). Signal-backed
// stand-in; `pushOwnSendSubmitted` is the test verb that fires a submit.
const [ownSubmitted, setOwnSubmitted] = createSignal<string | null>(null, { equals: false });
const pushOwnSendSubmitted = (key: string) => setOwnSubmitted(key);
// #693 — far-behind state for the pane under test (see the scrollback mock).
const [farBehind, setFarBehind] = createSignal<
  Record<string, { missed: number; resumeFrom: number }>
>({});
// #947 — the server-measured unread count for a pane whose loaded unread
// region is truncated (set by a jump that could only carry one page back).
// Stamped with the cursor it was measured `at`, so the pane spends it only
// while its frozen divider is still anchored to that same cursor.
// issue 2069 — `through` is the top of the run the pane can account for out
// of that measurement, so the record survives a cursor that moves through the
// rows the pane holds. Without it the record is not spendable at all.
const [measuredUnread, setMeasuredUnread] = createSignal<
  Record<string, { at: number; count: number; through: number }>
>({});
// #1094 — "an older page is on the wire for this key", the state the loading
// affordance renders from. Keyed the same way the store keys it.
const [loadingOlder, setLoadingOlder] = createSignal<Record<string, boolean>>({});
// Resolves TRUE by default (the swap happened) — the pane chains off the
// result to stand the marker latch back down on a failed jump.
const jumpToUnreadSpy = vi.fn((_slug: string, _name: string) => Promise.resolve(true));
// Returns the id it marked read; the pane re-latches its frozen divider to it.
const dismissFarBehindSpy = vi.fn((_slug: string, _name: string): number | null => 3);
// issue 2803 — the windows whose newest rows the pane does not hold.
const [unheld, setUnheld] = createSignal<Record<string, boolean>>({});
const returnToTailSpy = vi.fn((_slug: string, _name: string) => Promise.resolve(true));
vi.mock("../lib/scrollback", () => ({
  scrollbackByChannel: () => scrollback(),
  tailUnheld: (key: string) => unheld()[key] ?? false,
  returnToTail: (slug: string, name: string) => returnToTailSpy(slug, name),
  // BUGHUNT-2 B5: ScrollbackPane's onScroll calls `loadMore` when
  // scrollTop is near the top (CP14 B2). Stubbed as a no-op resolved
  // promise so the scroll-handler can complete without throwing on
  // tests that drive synthetic scroll events. The export name is
  // `loadMore` (production imports it as `loadMore as
  // loadMoreScrollback`).
  loadMore: vi.fn(() => Promise.resolve()),
  // #1094 — the in-flight read the older-page affordance renders from.
  // Signal-backed for the same reason `farBehindByChannel` is: a spec drives
  // the flag AFTER mount and the pane must re-render, which a plain-fn stub
  // cannot express.
  isLoadingOlder: (slug: string, name: string) => loadingOlder()[`${slug} ${name}`] ?? false,
  // #161: onScroll also calls `loadNewer` when the pane nears the BOTTOM
  // (forward-paging, production imports it as `loadNewer as
  // loadNewerScrollback`). Same no-op resolved-promise stub so synthetic
  // scroll events don't throw on the missing export.
  loadNewer: vi.fn(() => Promise.resolve()),
  // #159 item 2: the visibility-return effect now fires refreshScrollback
  // for activation freshness. Stubbed no-op resolved promise (these specs
  // assert scroll/marker behavior, not the REST catch-up).
  refreshScrollback: vi.fn(() => Promise.resolve()),
  lastOwnSend: () => ownSend(),
  ownSendSubmitted: () => ownSubmitted(),
  // #693 — the far-behind record for the rendered window (empty by default,
  // i.e. an ordinary contiguous pane) plus the jump verb the boundary row
  // fires. Signal-backed so a spec can flip a window into the far-behind
  // state after mount, the same way `setScrollback` drives the row list.
  farBehindByChannel: () => farBehind(),
  // #947 — signal-backed for the same reason as `farBehindByChannel`: a spec
  // drives the post-jump state (rows swapped, flag cleared, count carried).
  measuredUnreadByChannel: () => measuredUnread(),
  // Wrapped, not passed by reference: `vi.mock` is hoisted above the spy
  // declarations, so the factory may only DEFER to them.
  jumpToUnread: (slug: string, name: string) => jumpToUnreadSpy(slug, name),
  // issue 2333 — the mention tap's jump. Never requested here (its own suite
  // is jumpToMessage.test.ts), but grappa's source names it (issue 2512).
  jumpToMessage: vi.fn(() => Promise.resolve(false)),
  dismissFarBehind: (slug: string, name: string) => dismissFarBehindSpy(slug, name),
}));

vi.mock("../lib/networks", () => ({
  // #1255 — the INVITE row asks which sigils open a channel on this
  // network before offering its [Join] button.
  networkIdBySlug: () => 1,
  user: () => {
    const n = userNick();
    return n === null ? null : { kind: "user", id: "u1", name: n, inserted_at: "x" };
  },
  // Per-network IRC nick must mirror userNick() so ownNickForNetwork
  // resolves to the test's expected value (avoiding the cic H3
  // server-contract-violation branch that would null + log).
  // Bucket F H4: Network is now a discriminated union; the user
  // branch requires `kind: "user"` + connection_state fields.
  networks: () => [freenodeNetwork()],
  // issue 2719 — the INVITE row's [Join] goes through `joinChannel`, which
  // asks the store whether the network has a session before it joins.
  networkBySlug: (slug: string) => (slug === "freenode" ? freenodeNetwork() : undefined),
}));

const freenodeNetwork = () => ({
  kind: "user",
  id: 42,
  slug: "freenode",
  nick: userNick() ?? "alice",
  connection_state: "connected",
  connection_state_reason: null,
  connection_state_changed_at: null,
  inserted_at: "",
  updated_at: "",
});

// #280 — ScrollbackPane now mounts NextActiveButton inside its float
// stack (mobile). Stub the child: this suite unit-tests ScrollbackPane's
// own projection/scroll behavior, not the next-active affordance (covered
// by activeWindows unit tests + the #280 e2e). Stubbing it also keeps
// activeWindows' full reactive dependency graph (channelsBySlug /
// messagesUnread / mentions) out of this suite's mock surface.
vi.mock("../NextActiveButton", () => ({ default: () => null }));

// #370 — the keyword-highlight list. Signal-backed stand-in so a test can
// stage custom highlight patterns BEFORE render (the real store mirrors the
// server round-trip; here we drive its value directly). Mocking it also
// keeps highlightList's socket push verbs out of this suite's mock surface.
const [highlightPatternsSig, setHighlightPatternsForTest] = createSignal<string[]>([]);
vi.mock("../lib/highlightList", () => ({
  highlightPatterns: () => highlightPatternsSig(),
}));

// C7.6: queryWindows + socket mocked so UserContextMenu import doesn't crash.
const mockOpenQueryWindowState = vi.fn();
vi.mock("../lib/queryWindows", () => ({
  openQueryWindowState: (...args: unknown[]) => mockOpenQueryWindowState(...args),
  queryWindowsByNetwork: () => ({}),
  closeQueryWindowState: vi.fn(),
  setQueryWindowsByNetwork: vi.fn(),
  canonicalQueryNick: (_networkId: number, nick: string) => nick,
}));

vi.mock("../lib/socket", () => ({
  joinChannel: vi.fn(),
  pushChannelOp: vi.fn(),
  pushChannelDeop: vi.fn(),
  pushChannelVoice: vi.fn(),
  pushChannelDevoice: vi.fn(),
  pushChannelKick: vi.fn(),
  pushChannelBan: vi.fn(),
  pushWhois: vi.fn(),
}));

vi.mock("../lib/channelKey", () => ({
  // Deliberately NOT folding, unlike prod: the fixtures in this file key
  // `setScrollback` / `seedReadCursor` with raw names (`freenode NickServ`),
  // so a folding composite key would orphan every one of them. The identity
  // is safe here because no test drives two spellings of the same window.
  channelKey: (slug: string, name: string) => `${slug} ${name}`,
  // Faithful to the `${slug} ${name}` mock shape: split on the first space.
  // Needed once a test drives a real channel switch (the key-change effects
  // decode the leaving/arriving key); identity fold matches the mock's
  // non-folding channelKey.
  decodeChannelKey: (key: string) => {
    const i = key.indexOf(" ");
    return i < 0 ? null : { slug: key.slice(0, i), name: key.slice(i + 1) };
  },
  // #799 — this WAS the identity, which made the mock lie about the one thing
  // the function exists to do, so no test could ever observe a missing fold.
  // Spelled out inline rather than re-exporting the real `asciiFold`: a mock
  // that delegates to the module it stands in for cannot catch that module
  // regressing, and the `A-Z`-only fold table is one regex.
  canonicalChannel: (name: string) =>
    name.replace(/[A-Z]/g, (c) => String.fromCharCode(c.charCodeAt(0) + 32)),
}));

// C3.2: mock membersByChannel for JOIN-self banner tests
const mockMembersByChannel = vi.fn(() => ({}));
vi.mock("../lib/members", () => ({
  membersByChannel: () => mockMembersByChannel(),
}));

// CP29 R-4: mock readCursor with a SIGNAL-BACKED stand-in mirroring the
// production module's reactive contract — `last_read_message_id` (int)
// instead of the pre-flip server_time epoch ms. Reactivity matters
// because ScrollbackPane's `rows` createMemo reads the cursor and must
// re-run when a `read_cursor_set` WS event lands; without reactivity
// the marker pins with a stale count (the bug C7.3 surfaced and the
// new server-side-cursor model preserves at the cic boundary).
//
// `applyReadCursorSet` mirrors the prod API: forward-only signal write
// keyed on `(slug, channel)`. `seedReadCursor` is the test verb that
// stages a cursor BEFORE render — same shape as the prod `applyMeEnvelope`
// + `applyJoinReply` cold-load path.
const cacheKey = (networkSlug: string, channel: string) => `${networkSlug} ${channel}`;
const [readCursorStore, setReadCursorStore] = createSignal<Record<string, number>>({});
const seedReadCursor = (networkSlug: string, channel: string, messageId: number) => {
  setReadCursorStore((prev) => ({ ...prev, [cacheKey(networkSlug, channel)]: messageId }));
};
vi.mock("../lib/readCursor", () => ({
  getReadCursor: (networkSlug: string, channel: string): number | null => {
    const v = readCursorStore()[cacheKey(networkSlug, channel)];
    return v === undefined ? null : v;
  },
  applyReadCursorSet: (networkSlug: string, channel: string, lastReadMessageId: number): void => {
    setReadCursorStore((prev) => {
      const k = cacheKey(networkSlug, channel);
      const existing = prev[k];
      if (existing !== undefined && existing >= lastReadMessageId) return prev;
      return { ...prev, [k]: lastReadMessageId };
    });
  },
  applyMeEnvelope: vi.fn(),
  applyJoinReply: vi.fn(),
  setReadCursor: vi.fn().mockResolvedValue(undefined),
  clearReadCursors: vi.fn(() => setReadCursorStore({})),
}));

// No-silent-drops bucket 2: mock api.postJoin + auth.token so the
// INVITE [Join] CTA's handler doesn't hit the live REST/auth modules.
// `mockPostJoin` returns a resolved promise so the chained
// setSelectedChannel still runs.
const mockPostJoin = vi.fn().mockResolvedValue(undefined);
vi.mock("../lib/api", async (importOriginal) => {
  const actual = (await importOriginal()) as Record<string, unknown>;
  return {
    ...actual,
    postJoin: (...args: unknown[]) => mockPostJoin(...args),
  };
});
vi.mock("../lib/auth", () => ({
  token: () => "test-token",
}));
// issue 2454 — this browser's device id per network, as the identity sync
// finds it (`encryptedChats.ownDevice`): a signal here, so a test can name
// the device, or leave it unknown, and change it under a rendered row.
const [ownDevices, setOwnDevices] = createSignal<Record<string, string>>({});
vi.mock("../lib/encryptedChats", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/encryptedChats")>()),
  ownDevice: (slug: string): string | undefined => ownDevices()[slug],
}));
// issue 2625 — what the `$server` peek store answers for an open card, per
// network: a signal, so one test can open a card and every other test sees
// none. When the store opens and closes is serverPeek.test.ts's business; here
// only WHERE the pane puts the card is.
const [peekRows, setPeekRows] = createSignal<Record<string, ScrollbackMessage[]>>({});
vi.mock("../lib/serverPeek", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/serverPeek")>()),
  serverPeekRows: (slug: string): readonly ScrollbackMessage[] => peekRows()[slug] ?? [],
}));

import { type ChannelKey, channelKey } from "../lib/channelKey";
// #325 — the REAL channelTopic store (not mocked). `seedTopic` stages a topic
// entry so ScrollbackPane derives the #237 on-JOIN topic-join line; the #325
// block proves that line survives the #222 presence-hide filter.
import { seedTopic } from "../lib/channelTopic";
// #1914 — the REAL `/topic` answer store, for the same reason: the pane is
// its only reader, and what these tests assert IS that it reads it.
import { appendCommandOutput } from "../lib/commandOutput";
// issue 2486 — the REAL requests mirror: the card row is derived from it.
import { dropE2eRequest, putE2eRequest } from "../lib/e2eRequests";
// #1302 — the REAL ISUPPORT store (not mocked): the badge derives its level
// names from the network's own PREFIX, so what these tests seed here IS the
// input the derivation reads. Network id 1 is what the mocked
// `networkIdBySlug` above answers for every slug.
import { DEFAULT_ISUPPORT, seedIsupport } from "../lib/isupport";
// #222 — the REAL presence-filter module (not mocked). Its per-channel pref
// signal drives the rows() render filter; these imports let the wiring test
// seed/clear explicit prefs. `channelKey` is mocked above to `${slug} ${name}`
// so the keys below match what ScrollbackPane's `key()` produces.
import {
  clearChannelPresencePref,
  LARGE_CHANNEL_THRESHOLD,
  setChannelPresencePref,
} from "../lib/presenceFilter";
// issue 2512 — the pane draws whichever source it is handed; grappa's is the
// one every window but an encrypted query has, built on the mocks above.
import {
  type ArrivingLine,
  grappaScrollback,
  type ScrollbackSource,
} from "../lib/scrollbackSource";
// #310 — the #243 re-tap command signal. NOT mocked (real module): driving
// it exercises the SAME `scrollToBottomGesture` the floating scroll-to-bottom
// button's onClick invokes, so the unit test can prove the shared gesture
// advances the read cursor without needing the button to render (jsdom's
// zero-geometry keeps `atBottom` true, so the button never mounts).
import { requestScrollToBottom } from "../lib/scrollToBottomCommand";
import { appendTopicShow } from "../lib/topicShow";
import { dismissWhoisCard, setWhoisBundle } from "../lib/whoisCard";
import type { E2eRequestsWireRequest } from "../lib/wireTypes";
import SourcedPane, {
  formatTime,
  type Props as PaneProps,
  resetAutoFocusedJoinsForTest,
  samePlainData,
  shouldLockScrollGate,
  shouldRescueUnderfillLoadOlder,
} from "../ScrollbackPane";

// issue 2512 — the pane draws whichever source it is handed. Every test here
// but the last block draws grappa's scrollback, the source Shell hands both
// mounts: `ScrollbackPane` below is the pane with that source.
const ScrollbackPane = (props: Omit<PaneProps, "source">) => (
  <SourcedPane source={grappaScrollback} {...props} />
);

const fixture: ScrollbackMessage[] = [
  {
    id: 1,
    network: "freenode",
    channel: "#grappa",
    server_time: 1_700_000_000_000,
    kind: "privmsg",
    sender: "alice",
    body: "hello",
    meta: {},
  },
  {
    id: 2,
    network: "freenode",
    channel: "#grappa",
    server_time: 1_700_000_001_000,
    kind: "action",
    sender: "bob",
    body: "waves",
    meta: {},
  },
  {
    id: 3,
    network: "freenode",
    channel: "#grappa",
    server_time: 1_700_000_002_000,
    kind: "notice",
    sender: "ChanServ",
    body: "topic locked",
    meta: {},
  },
];

// #1302 — the #130 flicker gate hides the scrollback container (visibility,
// NOT display) until the activation scroll has settled, and an accessible name
// does not compute inside a hidden subtree: every name assertion below would
// read an empty string for a jsdom render artefact rather than for anything
// the badge did. Waiting the gate out establishes the durable state in which
// the name is the badge's own.
const waitForScrollbackVisible = async (): Promise<void> => {
  await waitFor(() => {
    expect(screen.getByTestId("scrollback")).not.toHaveStyle({ visibility: "hidden" });
  });
};

beforeEach(() => {
  vi.clearAllMocks();
  setScrollback({});
  setUserNick(null);
  setHighlightPatternsForTest([]);
  setDocVisible(true);
  setOwnSend(null);
  setLoadingOlder({});
  setUnheld({});
  mockMembersByChannel.mockReturnValue({});
  // Reset the C5.0 auto-focus shown-set between tests (test seam, see ScrollbackPane.tsx).
  resetAutoFocusedJoinsForTest();
  // #1302 — the ISUPPORT store is a module singleton, so a network seeded by
  // one test would leak into the next. Reseed the bahamut default.
  seedIsupport(1, DEFAULT_ISUPPORT);
  mockSetSelectedChannel.mockClear();
});

describe("ScrollbackPane", () => {
  it("renders an empty placeholder when no messages exist for the channel", () => {
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    expect(screen.getByText(/no messages yet/i)).toBeInTheDocument();
  });

  it("re-renders when the scrollback signal updates mid-mount (S51 reactivity pin)", async () => {
    // Pre-S51 the mock was a plain `vi.fn()` returning a value seeded
    // before render; this assertion would have stayed green even if
    // ScrollbackPane stopped tracking the signal reactively. With a
    // real Solid signal the test fails fast on a non-reactive refactor.
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    expect(screen.getByText(/no messages yet/i)).toBeInTheDocument();

    setScrollback({ "freenode #grappa": fixture });

    await waitFor(() => {
      expect(screen.getAllByTestId("scrollback-line")).toHaveLength(3);
    });
  });

  it("renders one line per message with kind-specific shape", () => {
    setScrollback({ "freenode #grappa": fixture });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines).toHaveLength(3);
    expect(lines[0]?.dataset.kind).toBe("privmsg");
    expect(lines[0]).toHaveTextContent("<alice>");
    expect(lines[0]).toHaveTextContent("hello");
    expect(lines[1]?.dataset.kind).toBe("action");
    expect(lines[1]).toHaveTextContent("* bob waves");
    expect(lines[2]?.dataset.kind).toBe("notice");
    expect(lines[2]).toHaveTextContent("-ChanServ-");
    expect(lines[2]).toHaveTextContent("topic locked");
  });

  it("strips the CTCP ACTION envelope at the action render layer", () => {
    // Server-side persists the wire-form body verbatim per the CLAUDE.md
    // CTCP "preserved as-is" rule (round-trip fidelity for ACTION + future
    // CTCP verbs). The renderer's :action branch unwraps the
    // `\x01ACTION ...\x01` envelope so the user sees just the inner text.
    // M10 (e2e) pins the same invariant against a real bahamut peer.
    const ctcpAction: ScrollbackMessage[] = [
      {
        id: 1,
        network: "n",
        channel: "#c",
        server_time: 1,
        kind: "action",
        sender: "bob",
        body: "\x01ACTION waves at the channel\x01",
        meta: {},
      },
    ];
    setScrollback({ "freenode #grappa": ctcpAction });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    const line = screen.getByTestId("scrollback-line");
    expect(line.dataset.kind).toBe("action");
    expect(line).toHaveTextContent("* bob waves at the channel");
    expect(line.textContent ?? "").not.toContain("\x01");
    expect(line.textContent ?? "").not.toContain("ACTION ");
  });

  it("renders an own CTCP query self-echo in the SOURCE window, target read from meta — #591/#640", () => {
    // #591 — the operator's own /ctcp + /ping self-echo back as a :privmsg
    // whose body is the raw \x01VERB args\x01 frame, tagged by the server with
    // typed meta.ctcp_verb / meta.ctcp_args (SSOT Grappa.IRC.CTCP.verb_args/1).
    // The render shows "→ CTCP VERB [args] to <target>" instead of the raw \x01.
    // cic reads the TYPED meta, never \x01 (the "one IRC parser" invariant).
    //
    // #640 — the echo is keyed to the SOURCE window the command was typed in
    // (msg.channel = "#grappa"), and the wire recipient rides meta.ctcp_target
    // ("bob"). The render MUST read the target OFF the message, not the routing
    // key. This fixture pins channel (the source) DISTINCT from the target —
    // exactly the conflation (channel == target) the pre-#640 fixture baked in,
    // which is what hid the split-window bug. Never assert the buggy shape.
    const ctcpSelfEcho: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa", // SOURCE window (where /ctcp was typed)
        server_time: 1,
        kind: "privmsg",
        sender: "alice",
        body: "\x01VERSION\x01",
        meta: { ctcp_verb: "VERSION", ctcp_args: "", ctcp_target: "bob" }, // wire recipient
      },
      {
        id: 2,
        network: "freenode",
        channel: "#grappa", // SOURCE window
        server_time: 2,
        kind: "privmsg",
        sender: "alice",
        body: "\x01PING 1706743200000\x01",
        meta: { ctcp_verb: "PING", ctcp_args: "1706743200000", ctcp_target: "bob" },
      },
    ];
    setScrollback({ "freenode #grappa": ctcpSelfEcho });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines).toHaveLength(2);
    // Target is the wire recipient (bob), read from meta.ctcp_target — NOT the
    // routing key (#grappa, the source window). The raw \x01 never renders.
    expect(lines[0]?.dataset.kind).toBe("privmsg");
    expect(lines[0]).toHaveTextContent("→ CTCP VERSION to bob");
    // The source window name must NEVER appear as the target (the #640 bug).
    expect(lines[0]?.textContent ?? "").not.toContain("#grappa");
    expect(lines[0]?.textContent ?? "").not.toContain("\x01");
    // Arg-carrying verb → the token rides after the verb, still to bob.
    expect(lines[1]).toHaveTextContent("→ CTCP PING 1706743200000 to bob");
    expect(lines[1]?.textContent ?? "").not.toContain("#grappa");
    expect(lines[1]?.textContent ?? "").not.toContain("\x01");
  });

  it("renders an own /notice self-echo in the SOURCE window, recipient read from meta — #1225", () => {
    // #1225 — the operator's own /notice self-echoes as a :notice row keyed to
    // the SOURCE window (msg.channel = "#grappa"), with the wire recipient in
    // meta.notice_target. The render must name the RECIPIENT and mark the row
    // outbound; reading the routing key instead would print the window the
    // operator is already looking at. Fixture keeps channel DISTINCT from
    // target so that conflation cannot pass.
    //
    // The second row is the inbound twin with the SAME sender and window: it
    // pins that the two directions render differently. Without it, a render
    // that ignored notice_target entirely would still satisfy the first
    // assertion's "-carol-"-free text.
    const notices: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa", // SOURCE window (where /notice was typed)
        server_time: 1,
        kind: "notice",
        sender: "alice", // us
        body: "rehash in 5",
        meta: { notice_target: "carol" }, // wire recipient
      },
      {
        id: 2,
        network: "freenode",
        channel: "#grappa",
        server_time: 2,
        kind: "notice",
        sender: "carol", // a peer's notice TO us — no notice_target
        body: "ack",
        meta: {},
      },
    ];
    setScrollback({ "freenode #grappa": notices });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines).toHaveLength(2);

    expect(lines[0]?.dataset.kind).toBe("notice");
    // Outbound: arrow + the RECIPIENT, never the source window.
    expect(lines[0]).toHaveTextContent("→ -carol- rehash in 5");
    expect(lines[0]?.textContent ?? "").not.toContain("#grappa");
    expect(lines[0]?.textContent ?? "").not.toContain("alice");

    // Inbound stays the untouched `-sender- body` shape — no arrow.
    expect(lines[1]).toHaveTextContent("-carol- ack");
    expect(lines[1]?.textContent ?? "").not.toContain("→");
  });

  it("badges a statusmsg row with its SIGIL and names the level out of sight — #1302", async () => {
    // #1247 — an ops-only NOTICE (`NOTICE @#chan`) is delivered to channel ops
    // only. #218 routes it to the channel window; without a badge it is
    // indistinguishable from the plain channel notice sitting next to it, so
    // the second row here is the control: the discriminator must be the badge,
    // not "it is a notice".
    //
    // #1302 — the VISIBLE row now carries the sigil, never a word: a
    // two-entry word table gave a `%` row a bare sigil next to two worded
    // ones, three rows with two vocabularies. The word survives in the title
    // and the accessible name, which this badge did not carry AT ALL before —
    // so a bare sigil would otherwise have reached a screen reader as an `@`
    // character and nothing else.
    const notices: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa",
        server_time: 1,
        kind: "notice",
        sender: "carol",
        body: "rehash in 5",
        meta: { statusmsg: "@" },
      },
      {
        id: 2,
        network: "freenode",
        channel: "#grappa",
        server_time: 2,
        kind: "notice",
        sender: "carol",
        body: "rehash in 5",
        meta: {},
      },
    ];
    setScrollback({ "freenode #grappa": notices });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    await waitForScrollbackVisible();
    const lines = screen.getAllByTestId("scrollback-line");

    const badge = within(lines[0] as HTMLElement).getByTestId("statusmsg-badge");
    expect(badge.textContent).toBe("@");
    expect(badge).toHaveAttribute("title", "delivered to ops only");
    expect(badge).toHaveAccessibleName("delivered to ops only");
    // …and reachable BY that name through a role that ARIA lets carry one.
    // The assertion above is not enough on its own: dom-accessibility-api
    // computes a name from a label on a bare <span> too, even though
    // role=generic is name-PROHIBITED and no AT owes us that reading. This
    // query fails on a badge that drops the role, which the name assertion
    // does not.
    expect(screen.getByRole("img", { name: "delivered to ops only" })).toBe(badge);
    // The body still renders — the badge annotates the row, it does not
    // replace it.
    expect(lines[0]).toHaveTextContent("-carol- rehash in 5");

    expect(within(lines[1] as HTMLElement).queryByTestId("statusmsg-badge")).toBeNull();
  });

  it("renders EVERY sigil of a multi-level run and names every level — #1302", async () => {
    // #1303 made `meta.statusmsg` the whole peeled RUN (`@+`, not `@`): a
    // STATUSMSG target reaches the UNION of the levels, so a badge written as
    // if the field were one character would silently drop a level from both
    // the row and the description. The `%` row is the other half of the
    // report: halfop used to render as a bare sigil with NO description at
    // all, and it is a NAMED level like any other now.
    const notices: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa",
        server_time: 1,
        kind: "notice",
        sender: "carol",
        body: "voiced folks",
        meta: { statusmsg: "@+" },
      },
      {
        id: 2,
        network: "freenode",
        channel: "#grappa",
        server_time: 2,
        kind: "privmsg",
        sender: "carol",
        body: "halfops chatter",
        meta: { statusmsg: "%" },
      },
    ];
    setScrollback({ "freenode #grappa": notices });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    await waitForScrollbackVisible();
    const lines = screen.getAllByTestId("scrollback-line");

    const run = within(lines[0] as HTMLElement).getByTestId("statusmsg-badge");
    expect(run.textContent).toBe("@+");
    expect(run).toHaveAccessibleName("delivered to ops and voice only");

    // A PRIVMSG can bear a STATUSMSG target too — the badge is a property of
    // the row, not of the notice arm.
    const halfop = within(lines[1] as HTMLElement).getByTestId("statusmsg-badge");
    expect(halfop.textContent).toBe("%");
    expect(halfop).toHaveAccessibleName("delivered to halfop only");
  });

  it("derives the level names from the network's OWN advertised PREFIX — #1302", async () => {
    // The whole point of deleting the hardcoded word table: on a network
    // advertising `PREFIX=(qaohv)~&@%+` a founder-only message must be named
    // "founder", which no two-entry constant can do.
    //
    // The map is built by JSON.parse of the serialisation MEASURED on the
    // production node, not by a hand-written literal in rank order: the
    // server's `Map.new/1` crosses the wire alphabetical by mode letter, and
    // a fixture written `{q, a, o, h, v}` would quietly test an order the
    // client never receives.
    seedIsupport(1, {
      ...DEFAULT_ISUPPORT,
      prefix: JSON.parse('{"a":"&","h":"%","o":"@","q":"~","v":"+"}'),
    });
    const notices: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa",
        server_time: 1,
        kind: "notice",
        sender: "carol",
        body: "founders only",
        meta: { statusmsg: "~" },
      },
      {
        id: 2,
        network: "freenode",
        channel: "#grappa",
        server_time: 2,
        kind: "notice",
        sender: "carol",
        body: "ops too",
        meta: { statusmsg: "@" },
      },
    ];
    setScrollback({ "freenode #grappa": notices });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    await waitForScrollbackVisible();
    const lines = screen.getAllByTestId("scrollback-line");

    const founder = within(lines[0] as HTMLElement).getByTestId("statusmsg-badge");
    expect(founder.textContent).toBe("~");
    expect(founder).toHaveAccessibleName("delivered to founder only");

    // Control: the level every network has still resolves on the rich map.
    expect(within(lines[1] as HTMLElement).getByTestId("statusmsg-badge")).toHaveAccessibleName(
      "delivered to ops only",
    );
  });

  it("falls back to the bare sigil when the network never advertised it — #1302", async () => {
    // The control for the test above, differing in ONE variable: the same `~`
    // row on the bahamut default (`PREFIX=(ohv)@%+`), where `~` maps to no
    // mode letter at all. There is no name to derive and cic must not invent
    // one — the description degrades to the sigil, which is still strictly
    // more than the nothing this badge carried before.
    const notices: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa",
        server_time: 1,
        kind: "notice",
        sender: "carol",
        body: "founders only",
        meta: { statusmsg: "~" },
      },
    ];
    setScrollback({ "freenode #grappa": notices });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    await waitForScrollbackVisible();
    const badge = screen.getByTestId("statusmsg-badge");

    expect(badge.textContent).toBe("~");
    expect(badge).toHaveAccessibleName("delivered to ~ only");
  });

  it("renders a /notice echo to a CHANNEL recipient — #1225", () => {
    // `/notice #ops text` is legal IRC and the form an operator reaches for;
    // the recipient being channel-shaped changes nothing about the render.
    const notices: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "dave", // source window: a query
        server_time: 1,
        kind: "notice",
        sender: "alice",
        body: "rehash in 5",
        meta: { notice_target: "#ops" },
      },
    ];
    setScrollback({ "freenode dave": notices });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="dave" kind="query" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines[0]).toHaveTextContent("→ -#ops- rehash in 5");
  });

  it("falls back to the routing key for a pre-#640 echo with no ctcp_target", () => {
    // Backward-compat: rows persisted before #640 were keyed to the TARGET
    // (msg.channel) and carry no meta.ctcp_target. The render falls back to
    // msg.channel so a historical "/ctcp #chan VERSION" echo still names the
    // right peer instead of a blank/undefined target.
    const legacy: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#chan",
        server_time: 1,
        kind: "privmsg",
        sender: "alice",
        body: "\x01VERSION\x01",
        meta: { ctcp_verb: "VERSION", ctcp_args: "" }, // no ctcp_target (pre-#640 row)
      },
    ];
    setScrollback({ "freenode #chan": legacy });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#chan" kind="channel" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines[0]).toHaveTextContent("→ CTCP VERSION to #chan");
  });

  it("renders an uncorrelated inbound CTCP notice from typed meta, never raw \\x01 — #641", () => {
    // #641 — an inbound CTCP reply (a NOTICE carrying \x01VERB [args]\x01) that
    // matches no pending query is NOT consumed by subscribe.ts's
    // maybeConsumeCtcpReply (which only claims a reply some outstanding question
    // of ours can account for). It
    // reaches this render, where — before the fix — the notice arm fell through
    // to the generic body render and leaked the raw \x01 delimiters into the DOM
    // (`-NickServ- ^APING^A`), breaking the "cic NEVER shows \x01" invariant that
    // only the privmsg arm (#591) had upheld.
    //
    // The server already classified it: meta.ctcp_verb is present (SSOT
    // Grappa.IRC.CTCP.verb_args/1 tags EVERY inbound CTCP notice at
    // event_router.ex:2236). cic reads the TYPED meta and renders a human INBOUND
    // line (← ... from <sender>) — it NEVER parses \x01.
    //
    // TRAP (#638): /ping NickServ now CORRELATES (token-less service PING replies
    // resolve), so a PING fixture would be consumed upstream and never reach this
    // render — green for the WRONG reason. #719 extended correlation to every
    // verb, so VERSION/TIME are no longer uncorrelatABLE either — what keeps this
    // fixture honest is that it seeds the store DIRECTLY, with no pending query
    // anywhere, which is exactly the unsolicited-probe-answer case. A correlated
    // non-PING reply reaches this same arm; it just arrives re-keyed.
    const ctcpNotice: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa",
        server_time: 1,
        kind: "notice",
        sender: "bob",
        body: "\x01VERSION irssi 1.4.5\x01",
        meta: { ctcp_verb: "VERSION", ctcp_args: "irssi 1.4.5" },
      },
      {
        id: 2,
        network: "freenode",
        channel: "#grappa",
        server_time: 2,
        kind: "notice",
        sender: "someclient",
        body: "\x01TIME Sat Aug 02 2026\x01",
        meta: { ctcp_verb: "TIME", ctcp_args: "Sat Aug 02 2026" },
      },
    ];
    setScrollback({ "freenode #grappa": ctcpNotice });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines).toHaveLength(2);
    // Human INBOUND line from typed meta: direction ← and "reply from <sender>",
    // reply payload (ctcp_args) rendered irssi-style after the sender.
    expect(lines[0]?.dataset.kind).toBe("notice");
    expect(lines[0]).toHaveTextContent("← CTCP VERSION reply from bob");
    expect(lines[0]).toHaveTextContent("irssi 1.4.5");
    // THE DEFECT: raw \x01 (U+0001) must NEVER reach the DOM.
    expect(lines[0]?.textContent ?? "").not.toContain("\x01");
    // General class, not the /ping instance: a stray TIME reply too.
    expect(lines[1]).toHaveTextContent("← CTCP TIME reply from someclient");
    expect(lines[1]).toHaveTextContent("Sat Aug 02 2026");
    expect(lines[1]?.textContent ?? "").not.toContain("\x01");
  });

  it("scrubs an INTERIOR \\x01 the server's one-trailing-strip left in typed CTCP meta — #641", () => {
    // The server's SSOT classifier (Grappa.IRC.CTCP.verb_args/1) strips only the
    // ONE optional TRAILING \x01, so a malformed or concatenated frame
    // (`\x01VERSION a\x01b\x01`, `\x01V x\x01\x01PING y\x01`) leaves an INTERIOR
    // \x01 in the TYPED verb/args. The plain not.toContain check on a clean
    // payload passes trivially; this fixture carries the delimiter INSIDE the
    // typed strings, so it goes red if the render stops scrubbing them. "cic
    // NEVER shows \x01" is absolute — the fix must hold for adversarial input,
    // not just a well-formed reply.
    const adversarial: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa",
        server_time: 1,
        kind: "notice",
        sender: "mallory",
        // verb + args each carry an interior delimiter (verb_args left them in).
        body: "\x01VE\x01RSION 1.0\x01evil\x01",
        meta: { ctcp_verb: "VE\x01RSION", ctcp_args: "1.0\x01evil" },
      },
      // The privmsg CTCP arm shares the same scrub (fix the class): an operator's
      // own echo with a stray delimiter must not leak it either.
      {
        id: 2,
        network: "freenode",
        channel: "#grappa",
        server_time: 2,
        kind: "privmsg",
        sender: "alice",
        body: "\x01PING to\x01ken\x01",
        meta: { ctcp_verb: "PING", ctcp_args: "to\x01ken", ctcp_target: "bob" },
      },
    ];
    setScrollback({ "freenode #grappa": adversarial });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines).toHaveLength(2);
    // Delimiters scrubbed from BOTH verb and args; NO U+0001 in the DOM.
    expect(lines[0]).toHaveTextContent("← CTCP VERSION reply from mallory: 1.0evil");
    expect(lines[0]?.textContent ?? "").not.toContain("\x01");
    expect(lines[1]).toHaveTextContent("→ CTCP PING token to bob");
    expect(lines[1]?.textContent ?? "").not.toContain("\x01");
  });

  it("renders the action row with one space between '*' and the nick (not two) — #457", () => {
    // Regression pin for #457: the :action arm rendered `*  nick` (two
    // spaces) while every sibling `*`-framed kind (join/part/quit/…) uses
    // the one-space `* ` chrome. The other action assertions above go
    // through toHaveTextContent, which normalises whitespace, so the double
    // space was silently untested. Assert the RAW textContent so the shared
    // `* ` convention is pinned on the action row either way.
    setScrollback({ "freenode #grappa": fixture });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    const actionLine = screen
      .getAllByTestId("scrollback-line")
      .find((l) => l.dataset.kind === "action");
    expect(actionLine).toBeDefined();
    // textContent is `HH:MM:SS * bob waves` (the timestamp gutter prefixes
    // every line), so assert on the `*`-to-body segment, not the whole string.
    const text = actionLine?.textContent ?? "";
    expect(text).toContain("* bob waves");
    expect(text).not.toContain("*  ");
  });

  it("renders all ten server kinds without falling through to PRIVMSG framing", () => {
    // Server `Grappa.Scrollback.Message.kind()` enum: ten kinds. Phase 5
    // presence-event capture will emit any of them on the wire; the
    // renderer must NOT render presence/op kinds with the `<sender>`
    // PRIVMSG angle-bracket framing. This test pins the contract: each
    // non-message kind renders `* sender <verb>` (irssi-shape) or
    // dash-framed (notice) — never angle-bracketed.
    const allKinds: ScrollbackMessage[] = [
      {
        id: 1,
        network: "n",
        channel: "#c",
        server_time: 1,
        kind: "privmsg",
        sender: "alice",
        body: "hi",
        meta: {},
      },
      {
        id: 2,
        network: "n",
        channel: "#c",
        server_time: 2,
        kind: "notice",
        sender: "ChanServ",
        body: "lock",
        meta: {},
      },
      {
        id: 3,
        network: "n",
        channel: "#c",
        server_time: 3,
        kind: "action",
        sender: "bob",
        body: "waves",
        meta: {},
      },
      {
        id: 4,
        network: "n",
        channel: "#c",
        server_time: 4,
        kind: "join",
        sender: "carol",
        body: null,
        meta: {},
      },
      {
        id: 5,
        network: "n",
        channel: "#c",
        server_time: 5,
        kind: "part",
        sender: "dave",
        body: "bye",
        meta: {},
      },
      {
        id: 6,
        network: "n",
        channel: "#c",
        server_time: 6,
        kind: "quit",
        sender: "eve",
        body: "ping timeout",
        meta: {},
      },
      {
        id: 7,
        network: "n",
        channel: "#c",
        server_time: 7,
        kind: "nick_change",
        sender: "frank",
        body: null,
        meta: { new_nick: "frank2" },
      },
      {
        id: 8,
        network: "n",
        channel: "#c",
        server_time: 8,
        kind: "mode",
        sender: "grace",
        body: null,
        meta: { modes: "+o", args: ["heidi"] },
      },
      {
        id: 9,
        network: "n",
        channel: "#c",
        server_time: 9,
        kind: "topic",
        sender: "ivan",
        body: "new topic",
        meta: {},
      },
      {
        id: 10,
        network: "n",
        channel: "#c",
        server_time: 10,
        kind: "kick",
        sender: "judy",
        body: "spam",
        meta: { target: "mallory" },
      },
    ];
    setScrollback({ "n #c": allKinds });
    render(() => <ScrollbackPane networkSlug="n" channelName="#c" kind="channel" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines).toHaveLength(10);

    // PRIVMSG: angle-bracket sender
    expect(lines[0]).toHaveTextContent("<alice>");
    // NOTICE: dash-framed sender
    expect(lines[1]).toHaveTextContent("-ChanServ-");
    expect(lines[1]).not.toHaveTextContent("<ChanServ>");
    // ACTION: irssi `* sender body`
    expect(lines[2]).toHaveTextContent("* bob waves");
    expect(lines[2]).not.toHaveTextContent("<bob>");

    // Presence + op kinds: NEVER angle-bracket framing.
    for (let i = 3; i < 10; i++) {
      expect(lines[i]).not.toHaveTextContent(`<${allKinds[i]?.sender}>`);
    }

    expect(lines[3]).toHaveTextContent("carol");
    expect(lines[3]).toHaveTextContent("#c");
    expect(lines[4]).toHaveTextContent("dave");
    expect(lines[5]).toHaveTextContent("eve");
    expect(lines[6]).toHaveTextContent("frank2");
    // Pin args adjacency to the modes flag — a refactor that rendered
    // `sets mode +o on #c heidi` (args at wrong position) would still
    // include both tokens but break readability.
    expect(lines[7]).toHaveTextContent("+o heidi");
    expect(lines[8]).toHaveTextContent("new topic");
    expect(lines[9]).toHaveTextContent("mallory");
  });

  it("renders an own-nick user-MODE row on $server as 'sets user mode' with no channel suffix (#154b)", () => {
    // EventRouter's user-MODE-on-self branch persists every own-nick mode
    // transition (+iS/+ixS at connect, +r at IDENTIFY, +a from services) to
    // the synthetic "$server" window. A user-mode has no channel, so the
    // mode arm keys off channel === SERVER_WINDOW_NAME to render "sets user
    // mode +x" and drop the "on <channel>" suffix that channel MODEs carry.
    const rows: ScrollbackMessage[] = [
      {
        id: 1,
        network: "n",
        channel: "$server",
        server_time: 1,
        kind: "mode",
        sender: "mez",
        body: null,
        meta: { modes: "+a", args: [] },
      },
    ];
    setScrollback({ "n $server": rows });
    render(() => <ScrollbackPane networkSlug="n" channelName="$server" kind="server" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines).toHaveLength(1);
    expect(lines[0]).toHaveTextContent("mez");
    expect(lines[0]).toHaveTextContent("sets user mode +a");
    // Must NOT paint the channel-MODE "on <channel>" suffix.
    expect(lines[0]).not.toHaveTextContent("on $server");
    expect(lines[0]).not.toHaveTextContent("<mez>");
  });

  it("scopes scrollback to the (slug, channel) pair via channelKey", () => {
    setScrollback({
      "freenode #grappa": fixture,
      "freenode #cicchetto": [
        {
          id: 99,
          network: "freenode",
          channel: "#cicchetto",
          server_time: 1,
          kind: "privmsg",
          sender: "x",
          body: "different channel",
          meta: {},
        },
      ],
    });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#cicchetto" kind="channel" />);
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines).toHaveLength(1);
    expect(lines[0]).toHaveTextContent("different channel");
  });

  // P4-1 Q10: ScrollbackPane is now compose-free; ComposeBox owns the
  // textarea + send button. The legacy compose tests moved to
  // ComposeBox.test.tsx.
  it("does NOT render the inline compose form (P4-1 split)", () => {
    setScrollback({ "freenode #grappa": fixture });
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
    expect(document.querySelector("textarea")).toBeNull();
    expect(document.querySelector("form.compose")).toBeNull();
  });

  // #1505 — `TOPIC #chan :` (empty trailing) is how an operator CLEARS a
  // topic. The server persists the row with `body: ""` (the empty string the
  // wire carried; #1500 pinned "" over NULL). The generic arm renders
  // `changed topic: ` + `<MircBody body="">`, and `parseMircFormat("")`
  // returns zero runs — so the line asserts "changed" and then shows nothing,
  // which reads as a truncated render rather than as a cleared topic.
  describe("#1505 — an empty topic body renders as CLEARED, not as a truncation", () => {
    const topicRow = (body: string | null) => ({
      id: 1,
      network: "freenode",
      channel: "#a",
      server_time: 100,
      kind: "topic" as const,
      sender: "alice",
      body,
      meta: {},
    });

    it("says the topic was cleared and never claims it was 'changed'", () => {
      setScrollback({ "freenode #a": [topicRow("")] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />);
      const line = screen.getAllByTestId("scrollback-line")[0];
      expect(line).toHaveTextContent("* alice cleared the topic");
      expect(line).not.toHaveTextContent("changed topic");
    });

    // The `body: null` shape is not produced by the TOPIC path (the row is
    // body-required-relaxed, not body-dropped), but the renderer's own `??`
    // makes it reachable from any cold-deploy backfill row. Absence and
    // emptiness both mean "there is no topic", so they render the same.
    it("renders the cleared wording for a null body too", () => {
      setScrollback({ "freenode #a": [topicRow(null)] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />);
      expect(screen.getAllByTestId("scrollback-line")[0]).toHaveTextContent(
        "* alice cleared the topic",
      );
    });

    // The non-empty arm is the control: the cleared branch must not swallow a
    // real topic change. A whitespace-only topic is NOT cleared — it is a
    // topic made of spaces, which the wire carried and which `topicJoinLine`
    // separately declines to PRINT; the row still reports the change.
    it("still reports a real change, including a whitespace-only topic", () => {
      setScrollback({ "freenode #a": [topicRow("new topic"), { ...topicRow(" "), id: 2 }] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />);
      const lines = screen.getAllByTestId("scrollback-line");
      expect(lines[0]).toHaveTextContent("* alice changed topic: new topic");
      expect(lines[1]).toHaveTextContent("changed topic");
      expect(lines[1]).not.toHaveTextContent("cleared the topic");
    });
  });

  describe("mention highlight (P4-1)", () => {
    it("adds .scrollback-mention to lines that mention the user's nick", () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #a": [
          {
            id: 1,
            network: "freenode",
            channel: "#a",
            server_time: 100,
            kind: "privmsg",
            sender: "alice",
            body: "hi vjt!",
            meta: {},
          },
        ],
      });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />
      ));
      const line = container.querySelector('[data-kind="privmsg"]');
      expect(line?.classList.contains("scrollback-mention")).toBe(true);
    });

    it("case-insensitive match: uppercase mention still highlights", () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #a": [
          {
            id: 2,
            network: "freenode",
            channel: "#a",
            server_time: 100,
            kind: "privmsg",
            sender: "alice",
            body: "VJT around?",
            meta: {},
          },
        ],
      });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />
      ));
      const line = container.querySelector('[data-kind="privmsg"]');
      expect(line?.classList.contains("scrollback-mention")).toBe(true);
    });

    it("word-boundary: substring match inside another word does NOT highlight", () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #a": [
          {
            id: 3,
            network: "freenode",
            channel: "#a",
            server_time: 100,
            kind: "privmsg",
            sender: "alice",
            body: "vjtfoo bar",
            meta: {},
          },
        ],
      });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />
      ));
      const line = container.querySelector('[data-kind="privmsg"]');
      expect(line?.classList.contains("scrollback-mention")).toBe(false);
    });

    it("no-mention privmsg has no .scrollback-mention class", () => {
      setUserNick("vjt");
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const lines = screen.getAllByTestId("scrollback-line");
      for (const line of lines) {
        expect(line.classList.contains("scrollback-mention")).toBe(false);
      }
    });

    it("non-privmsg kinds never highlight even if body matches nick", () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #a": [
          {
            id: 4,
            network: "freenode",
            channel: "#a",
            server_time: 100,
            kind: "topic",
            sender: "alice",
            body: "vjt set this",
            meta: {},
          },
        ],
      });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />
      ));
      const line = container.querySelector('[data-kind="topic"]');
      expect(line?.classList.contains("scrollback-mention")).toBe(false);
    });

    // #370 — a message matching a CUSTOM highlight word (from /hilight) must
    // get the SAME in-place visual emphasis an own-nick mention gets: the
    // SAME classes fire, so the CSS is byte-identical. Before #370 the visual
    // matcher only ever saw the own nick, so a custom-word line rendered plain
    // even though the (server-side) notification fired.
    it("adds .scrollback-mention AND .scrollback-highlight to a privmsg matching a custom highlight word", () => {
      setUserNick("vjt");
      setHighlightPatternsForTest(["deploy"]);
      setScrollback({
        "freenode #a": [
          {
            id: 1,
            network: "freenode",
            channel: "#a",
            server_time: 100,
            kind: "privmsg",
            sender: "alice",
            // NO own nick — the highlight is driven purely by the custom word.
            body: "the deploy is done",
            meta: {},
          },
        ],
      });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />
      ));
      const line = container.querySelector('[data-kind="privmsg"]');
      expect(line?.classList.contains("scrollback-mention")).toBe(true);
      expect(line?.classList.contains("scrollback-highlight")).toBe(true);
    });

    it("custom-word match is case-insensitive and word-boundary bounded", () => {
      setUserNick("vjt");
      setHighlightPatternsForTest(["deploy"]);
      setScrollback({
        "freenode #a": [
          {
            id: 1,
            network: "freenode",
            channel: "#a",
            server_time: 100,
            kind: "privmsg",
            sender: "alice",
            body: "DEPLOY finished",
            meta: {},
          },
          {
            id: 2,
            network: "freenode",
            channel: "#a",
            server_time: 101,
            kind: "privmsg",
            sender: "alice",
            // substring inside a larger word → not a match
            body: "deployment scheduled",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />);
      const lines = screen.getAllByTestId("scrollback-line");
      expect(lines[0]?.classList.contains("scrollback-highlight")).toBe(true);
      expect(lines[1]?.classList.contains("scrollback-highlight")).toBe(false);
      expect(lines[1]?.classList.contains("scrollback-mention")).toBe(false);
    });

    it("with NO custom patterns configured, a non-nick line stays a plain row", () => {
      // Regression guard: the empty pattern list must not spuriously highlight.
      setUserNick("vjt");
      setHighlightPatternsForTest([]);
      setScrollback({
        "freenode #a": [
          {
            id: 1,
            network: "freenode",
            channel: "#a",
            server_time: 100,
            kind: "privmsg",
            sender: "alice",
            body: "the deploy is done",
            meta: {},
          },
        ],
      });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#a" kind="channel" />
      ));
      const line = container.querySelector('[data-kind="privmsg"]');
      expect(line?.classList.contains("scrollback-mention")).toBe(false);
      expect(line?.classList.contains("scrollback-highlight")).toBe(false);
    });
  });

  describe("C5.0 — own-nick JOIN auto-focus-switch (UX-5 BJ)", () => {
    // C5.0 — JOIN-self auto-focus-switch (spec #7):
    // When own nick's JOIN event appears in scrollback, the pane MUST call
    // setSelectedChannel to switch focus to that channel. This is a user
    // action (the user issued /join) so the cluster-wide focus-only-on-
    // user-action rule is not violated — the focus-rule invariant tests
    // assert that OTHER-user joins do NOT shift focus.
    //
    // UX-5 BJ (2026-05-19): pre-BJ this contract was entangled with the
    // "JOIN-self banner" mount in the same `createEffect`. BJ killed the
    // banner and the focus side-effect lives on alone via the
    // `shouldAutoFocusOnOwnJoin` memo + `autoFocusedJoins` Set. The
    // assertions below pin the surviving contract.
    it("calls setSelectedChannel when own nick JOIN event shows up in scrollback (C5.0)", async () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "join",
            sender: "vjt",
            body: null,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await waitFor(() => {
        expect(mockSetSelectedChannel).toHaveBeenCalledWith({
          networkSlug: "freenode",
          channelName: "#grappa",
          kind: "channel",
        });
      });
    });

    it("does NOT call setSelectedChannel when the JOIN sender is not own nick", async () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "join",
            sender: "alice",
            body: null,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // Give reactive effects time to settle.
      await new Promise((r) => setTimeout(r, 20));
      expect(mockSetSelectedChannel).not.toHaveBeenCalled();
    });
  });

  // C7.1: Day-separator lines. #422 Part 2: the FIRST rendered row now
  // always carries a leading day-separator (labeled from its own
  // `server_time`), so a window opened out of the Archive holding a single
  // old message shows the date instead of a bare `HH:MM`.
  describe("day-separator lines (C7.1)", () => {
    it("renders a leading day-separator before the first row even when all messages share a day (#422)", () => {
      const sameDayMsgs: ScrollbackMessage[] = [
        {
          id: 1,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "hello",
          meta: {},
        },
        {
          id: 2,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_001,
          kind: "privmsg",
          sender: "bob",
          body: "world",
          meta: {},
        },
      ];
      setScrollback({ "freenode #grappa": sameDayMsgs });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // Exactly one separator (the leading one) — same-day rows add no more.
      expect(screen.getAllByTestId("day-separator")).toHaveLength(1);
      const sep = screen.getByTestId("day-separator");
      expect(sep.textContent?.trim()).toBeTruthy();
      // It precedes the first message row in DOM order.
      const [firstLine] = screen.getAllByTestId("scrollback-line");
      expect(firstLine).toBeDefined();
      if (firstLine) {
        expect(
          sep.compareDocumentPosition(firstLine) & Node.DOCUMENT_POSITION_FOLLOWING,
        ).toBeTruthy();
      }
    });

    it("labels the leading separator from a lone archived message's day (#422 archive case)", () => {
      const loneOldMsg: ScrollbackMessage[] = [
        {
          id: 1,
          network: "freenode",
          channel: "peer",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "peer",
          body: "old DM, no date before #422",
          meta: {},
        },
      ];
      setScrollback({ "freenode peer": loneOldMsg });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="peer" kind="query" />);
      expect(screen.getAllByTestId("day-separator")).toHaveLength(1);
      expect(screen.getByTestId("day-separator").textContent?.trim()).toBeTruthy();
    });

    it("renders a leading + a between separator for messages on different days", () => {
      const twoDayMsgs: ScrollbackMessage[] = [
        {
          id: 1,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "yesterday",
          meta: {},
        },
        {
          id: 2,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000 + 86_400_000,
          kind: "privmsg",
          sender: "bob",
          body: "today",
          meta: {},
        },
      ];
      setScrollback({ "freenode #grappa": twoDayMsgs });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // #422: leading separator (day1) + the between separator (day2) = 2.
      const separators = screen.getAllByTestId("day-separator");
      expect(separators).toHaveLength(2);
      expect(screen.getAllByTestId("scrollback-line")).toHaveLength(2);
    });

    it("renders multiple day-separators for messages across 3 days", () => {
      const threeDayMsgs: ScrollbackMessage[] = [
        {
          id: 1,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "day1",
          meta: {},
        },
        {
          id: 2,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000 + 86_400_000,
          kind: "privmsg",
          sender: "bob",
          body: "day2",
          meta: {},
        },
        {
          id: 3,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000 + 2 * 86_400_000,
          kind: "privmsg",
          sender: "carol",
          body: "day3",
          meta: {},
        },
      ];
      setScrollback({ "freenode #grappa": threeDayMsgs });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // #422: leading separator + 2 between-day separators = 3.
      const separators = screen.getAllByTestId("day-separator");
      expect(separators).toHaveLength(3);
    });
  });

  // Presence-event user@host (irssi-style "nick [user@host] has ...").
  describe("presence user@host rendering", () => {
    const cases: { kind: ScrollbackMessage["kind"]; verb: string }[] = [
      { kind: "join", verb: "has joined" },
      { kind: "part", verb: "has left" },
      { kind: "quit", verb: "has quit" },
    ];

    for (const { kind, verb } of cases) {
      it(`renders [user@host] from meta on ${kind} events`, () => {
        setScrollback({
          "freenode #grappa": [
            {
              id: 1,
              network: "freenode",
              channel: "#grappa",
              server_time: 1_700_000_000_000,
              kind,
              sender: "alice",
              body: kind === "join" ? null : "later",
              meta: { sender_user: "~al", sender_host: "host.example.com" },
            },
          ],
        });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const line = screen.getByTestId("scrollback-line");
        expect(line.textContent).toContain("alice [~al@host.example.com]");
        expect(line.textContent).toContain(verb);
        setScrollback({});
      });
    }

    it("omits the bracket when meta carries no user@host (cloaked prefix)", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "join",
            sender: "alice",
            body: null,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).not.toContain("@");
      expect(line.textContent).toContain("alice");
    });
  });

  // issue 2693 review F2 — `OFFERS_ROW_BAN` is the record that decides which
  // rows' message menu carries the ban rows (issue 2346). The rows themselves
  // are pinned in MessageContextMenu.test.tsx / opsMenu.test.ts; what is
  // pinned here is the pane's answer per kind, read off the menu the row's
  // own right-click opens. The privmsg row carries a host (the server's
  // `sender_meta` writes one on every user-prefixed row), so its null says the
  // kind decided, not a missing host.
  describe("issue 2693 — which rows' message menu offers the ban rows", () => {
    afterEach(() => closeMessageMenu());

    const HOST_META = { sender_user: "~g", sender_host: "flapper.example.net" };
    const rowOf = (
      kind: ScrollbackMessage["kind"],
      body: string | null,
      meta: ScrollbackMessage["meta"],
    ): ScrollbackMessage => ({
      id: 1,
      network: "freenode",
      channel: "#grappa",
      server_time: 1_700_000_000_000,
      kind,
      sender: "Guest123",
      body,
      meta,
    });
    const rightClickTheRow = (msg: ScrollbackMessage): void => {
      setScrollback({ "freenode #grappa": [msg] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      screen
        .getByTestId("scrollback-line")
        .dispatchEvent(new MouseEvent("contextmenu", { bubbles: true }));
    };

    it.each([
      ["join", null],
      ["part", "later"],
      ["quit", "Ping timeout"],
    ] as const)("a %s row's message menu offers the ban rows with the row's host", (kind, body) => {
      rightClickTheRow(rowOf(kind, body, HOST_META));
      expect(messageMenu()?.ban).toMatchObject({
        networkId: 42,
        networkSlug: "freenode",
        channelName: "#grappa",
        nick: "Guest123",
        host: "flapper.example.net",
      });
    });

    it.each([
      ["mode", null, { modes: "+o", args: ["heidi"] }],
      ["kick", "spam", { target: "mallory" }],
      ["privmsg", "hello", { sender_kind: "user", ...HOST_META }],
    ] as const)("a %s row's message menu offers no ban rows", (kind, body, meta) => {
      rightClickTheRow(rowOf(kind, body, meta));
      // The menu DID open — a null `ban` on a menu that never opened would
      // pass this test without the record saying anything.
      expect(messageMenu()).not.toBeNull();
      expect(messageMenu()?.ban).toBeNull();
    });
  });

  // #1950 — a scrollback row is a RECORD of a past event, never a view of
  // "now", so no nick on one may take its glyph from the LIVE members store.
  //
  // `prefixFor`'s live branch re-derived the glyph at every render, so a nick
  // opped AFTER the event retroactively re-prefixed their own history. On a
  // `join` it states something that cannot ever have been true — JOIN carries
  // no grade on the wire; the `@` arrives later in a separate MODE — and
  // anyone with ChanServ auto-op reads every one of their own joins as
  // `@nick`. On a `part`/`quit`/`kick` the row was reported in the field as
  // `* @ULIAK [...] has quit (...)`, which is the same defect wearing the
  // "they were still in the store" mask: any later re-render of that row,
  // after the nick rejoined and was re-opped, re-prefixes it.
  //
  // This is exactly the class #25 removed from CONTENT rows (which read the
  // server's send-time `meta.sender_prefix` snapshot), left standing on the
  // record rows. There is nothing to snapshot here: a record row's correct
  // glyph is always none.
  //
  // `mode` was argued as a survivor — "its subject IS the grade change, so the
  // live read is honest" — and the reporter closed that too, with a repro that
  // refutes itself on its face:
  //
  //     20:58:09 * @Mezmerize sets mode +o Mezmerize on #grappa
  //
  // The `@` is being GRANTED by that very line, so the setter provably did not
  // hold it when the event happened. No knowledge of the channel's history is
  // needed to see the render is wrong. The general form is the same as every
  // other record row: a `mode` row states who set the mode THEN, and painting
  // the setter with their grade at render time re-prefixes history — someone
  // deopped since reads plain on the line where they were opping people.
  //
  // So the perimeter is total: no live-derived glyph on ANY scrollback row,
  // and `prefixFor` keeps only its #25 snapshot branch. Nothing is carved out,
  // which is why the raw-event arms are pinned here too — including the one
  // case where their live read produced a visible glyph rather than "" by
  // construction (an INVITE into a channel we are already in).
  describe("#1950 record rows carry no live-derived mode glyph", () => {
    // channelKey is mocked to `${slug} ${name}`.
    const RECORD_KEY = "freenode #glyph" as ChannelKey;
    const SERVER_KEY = "freenode $server" as ChannelKey;

    // Three members — far below LARGE_CHANNEL_THRESHOLD, so the #222 presence
    // filter leaves join/part/quit/nick_change rendered with the pref unset.
    // `alice` and `carol` hold @ RIGHT NOW; that is the whole premise.
    //
    // The `$server` entry is DELIBERATELY unrealistic — a synthetic server
    // window has no member list, which is exactly why the user-MODE arm used
    // to be safe by accident rather than by rule. Seeding one is what makes
    // that case's assertion falsifiable instead of vacuous: it proves the arm
    // cannot read the store even when the store has something to say.
    const oppedMembers = () => ({
      [RECORD_KEY]: [
        { nick: "alice", modes: ["@"] },
        { nick: "carol", modes: ["@"] },
        { nick: "dave", modes: [] },
      ],
      [SERVER_KEY]: [{ nick: "alice", modes: ["@"] }],
    });

    const recordRow = (
      kind: ScrollbackMessage["kind"],
      extra: Partial<ScrollbackMessage>,
    ): ScrollbackMessage => ({
      id: 1,
      network: "freenode",
      channel: "#glyph",
      server_time: 1_700_000_000_000,
      kind,
      sender: "alice",
      body: null,
      meta: {},
      ...extra,
    });

    const renderRow = (msg: ScrollbackMessage, channelName: string): HTMLElement => {
      mockMembersByChannel.mockReturnValue(oppedMembers());
      setScrollback({ [`freenode ${channelName}` as ChannelKey]: [msg] });
      render(() => (
        <ScrollbackPane networkSlug="freenode" channelName={channelName} kind="channel" />
      ));
      return screen.getByTestId("scrollback-line");
    };

    afterEach(() => {
      clearChannelPresencePref(RECORD_KEY);
      clearChannelPresencePref(SERVER_KEY);
      setScrollback({});
    });

    const cases: { name: string; channelName: string; msg: ScrollbackMessage }[] = [
      { name: "join", channelName: "#glyph", msg: recordRow("join", {}) },
      { name: "part", channelName: "#glyph", msg: recordRow("part", { body: "brb" }) },
      {
        name: "quit",
        channelName: "#glyph",
        msg: recordRow("quit", { body: "Read/Dead Error: Input/output error" }),
      },
      {
        name: "nick_change",
        channelName: "#glyph",
        msg: recordRow("nick_change", { meta: { new_nick: "alice2" } }),
      },
      { name: "topic", channelName: "#glyph", msg: recordRow("topic", { body: "the new topic" }) },
      // `kick` carries TWO live glyphs — the kicker through the sender span
      // and the VICTIM through its own NickText. A victim is out of the
      // channel the instant the event lands, so an `@` on them can only have
      // come from a later rejoin-and-reop. Both must be gone.
      {
        name: "kick",
        channelName: "#glyph",
        msg: recordRow("kick", { sender: "carol", meta: { target: "alice" } }),
      },
      // A channel MODE set by someone who holds @ now. Even where the live
      // glyph happens to be TRUE, it is still derived from "now" on a row that
      // reports "then" — the contract is about the derivation, not the value.
      {
        name: "mode (channel)",
        channelName: "#glyph",
        msg: recordRow("mode", { meta: { modes: "+o", args: ["dave"] } }),
      },
      // The reporter's own line: `* @Mezmerize sets mode +o Mezmerize`. Setter
      // and target are one nick, so the row itself is the evidence the setter
      // held nothing at the time — the `@` is what this line grants.
      {
        name: "mode (self-op — the row that grants the glyph it was painted with)",
        channelName: "#glyph",
        msg: recordRow("mode", { meta: { modes: "+o", args: ["alice"] } }),
      },
      // #154(b) user-MODE on the synthetic server window. Its live read
      // returned "" only because a `$server` key is never populated; with the
      // key seeded above, the OLD code paints an `@` on a row that has no
      // channel grade to speak of at all.
      {
        name: "mode (user mode on $server)",
        channelName: "$server",
        msg: recordRow("mode", { channel: "$server", meta: { modes: "+i" } }),
      },
      // The raw-event residual this fix retires: an INVITE persisted on a
      // channel we are ALREADY in, so `membersByChannel()` DOES have an entry
      // and the inviter's live grade reached the row. Every other raw verb
      // lands on `$server` and returned "" by construction — which is an
      // accident of routing, not a rule, and is why the rule now lives in
      // `prefixFor` instead.
      {
        name: "server_event INVITE into a channel we are already in",
        channelName: "#glyph",
        msg: recordRow("server_event", {
          sender: "carol",
          meta: { raw_verb: "INVITE", raw_sender: "carol", raw_params: ["grappa", "#glyph"] },
        }),
      },
    ];

    for (const { name, channelName, msg } of cases) {
      it(`renders a ${name} row with no mode glyph although the nick holds @ now`, () => {
        const line = renderRow(msg, channelName);
        // The row rendered and names the nick — otherwise the absence below
        // would be the absence of a row, not the absence of a glyph.
        expect(line.textContent).toContain(msg.sender);
        expect(line.querySelectorAll(".nick-prefix")).toHaveLength(0);
      });
    }

    // The block's own positive control. It can no longer be a `mode` row —
    // that row is now one of the absences — so it is the ONE glyph path this
    // fix deliberately leaves standing: #25's send-time snapshot on a CONTENT
    // row, rendered through the same component, the same fixture and the same
    // `.nick-prefix` selector the ten assertions above read.
    //
    // What it proves: a glyph CAN reach the DOM here, so those ten absences
    // are not an artefact of a mocked-away NickText or a stale selector.
    // What it does NOT prove: that the LIVE store would have supplied one —
    // after this fix nothing in the module reads it, so no in-block assertion
    // can. That half is carried by the pre-fix RED measurement recorded in
    // the commit body, which is the only place it can honestly live.
    it("POSITIVE CONTROL — a content row still shows its #25 snapshot glyph here", () => {
      const line = renderRow(
        recordRow("privmsg", { body: "hello", meta: { sender_prefix: "@" } }),
        "#glyph",
      );
      const glyphs = line.querySelectorAll(".scrollback-sender .nick-prefix");
      expect(glyphs).toHaveLength(1);
      expect(glyphs[0]?.textContent).toBe("@");
    });
  });

  // C7.2: Muted-events rendering.
  describe("muted-event rendering (C7.2)", () => {
    it("applies .scrollback-muted class to JOIN events", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "join",
            sender: "alice",
            body: null,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-muted")).toBe(true);
    });

    it("applies .scrollback-muted to PART, QUIT, MODE, NICK, TOPIC, KICK events", () => {
      const mutedKinds: ScrollbackMessage["kind"][] = [
        "part",
        "quit",
        "mode",
        "nick_change",
        "topic",
        "kick",
      ];
      for (const kind of mutedKinds) {
        setScrollback({
          "freenode #grappa": [
            {
              id: 1,
              network: "freenode",
              channel: "#grappa",
              server_time: 1_700_000_000_000,
              kind,
              sender: "alice",
              body: null,
              meta:
                kind === "nick_change"
                  ? { new_nick: "alice2" }
                  : kind === "mode"
                    ? { modes: "+o", args: [] }
                    : kind === "kick"
                      ? { target: "bob" }
                      : {},
            },
          ],
        });
        const { unmount } = render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const line = screen.getByTestId("scrollback-line");
        expect(line.classList.contains("scrollback-muted")).toBe(true);
        unmount();
        setScrollback({});
      }
    });

    it("does NOT apply .scrollback-muted to PRIVMSG events", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-muted")).toBe(false);
    });

    it("does NOT apply .scrollback-muted to NOTICE or ACTION events", () => {
      for (const kind of ["notice", "action"] as const) {
        setScrollback({
          "freenode #grappa": [
            {
              id: 1,
              network: "freenode",
              channel: "#grappa",
              server_time: 1_700_000_000_000,
              kind,
              sender: "alice",
              body: "something",
              meta: {},
            },
          ],
        });
        const { unmount } = render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const line = screen.getByTestId("scrollback-line");
        expect(line.classList.contains("scrollback-muted")).toBe(false);
        unmount();
        setScrollback({});
      }
    });
  });

  // C7.4: Scroll-to-bottom floating button.
  describe("scroll-to-bottom button (C7.4)", () => {
    it("does not render scroll-to-bottom button when at bottom (initial state)", () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // Initially atBottom = true; button should not be visible.
      expect(screen.queryByTestId("scroll-to-bottom")).toBeNull();
    });
  });

  // #608 — CHARACTERIZATION of the geometric at-bottom → button contract, ahead
  // of the `atBottom` → `followMode` + `atBottomNow` split (deep-review §6.1).
  // jsdom has no layout, but `onScroll`'s distance is pure arithmetic over
  // scrollTop/scrollHeight/clientHeight, so `defineProperty`'d geometry + a
  // dispatched `scroll` event exercises the EXACT branches the split touches:
  // `onScroll`'s at-bottom flip and the floating button's `<Show>` read. The
  // full scroll physics live in the chromium e2e (issue280/289,
  // login-advanced-scroll-reachability — webkit ≠ iOS scroll,
  // feedback_playwright_webkit_not_ios_scroll); this locks the unit-observable
  // half so the split (which moves the button onto `atBottomNow` and the
  // tail-follow onto `followMode`) cannot silently regress the button. These
  // assert CURRENT behavior and MUST stay green verbatim across the split.
  describe("#608 — floating button tracks the geometric at-bottom state", () => {
    const overflowing = (list: HTMLDivElement, scrollTop: number): void => {
      Object.defineProperty(list, "scrollHeight", { value: 5000, configurable: true });
      Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
      Object.defineProperty(list, "scrollTop", {
        value: scrollTop,
        writable: true,
        configurable: true,
      });
    };

    it("surfaces the button on an operator scroll-up and hides it again at the tail", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;

      // At the tail (initial state) → no button.
      expect(screen.queryByTestId("scroll-to-bottom")).toBeNull();

      // Scroll DOWN first (establishes lastScrollTop), then UP: the follow
      // authority flips false ONLY when scrollTop DECREASES (the #168 guard).
      overflowing(list, 400);
      list.dispatchEvent(new Event("scroll"));
      list.scrollTop = 100; // distance 5000-100-500 = 4400 > 50 AND 100 < 400 → scroll-up
      list.dispatchEvent(new Event("scroll"));
      await waitFor(() => {
        expect(screen.queryByTestId("scroll-to-bottom")).not.toBeNull();
      });

      // Return to the tail → button hides again (distance within threshold).
      list.scrollTop = 4500; // distance 5000-4500-500 = 0 <= 50 → reach-tail
      list.dispatchEvent(new Event("scroll"));
      await waitFor(() => {
        expect(screen.queryByTestId("scroll-to-bottom")).toBeNull();
      });
    });

    it("keeps the button hidden on a content-grow above the fold (scrollTop not decreased — #168)", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;

      // Following the tail (distance 0 → at bottom, button hidden).
      overflowing(list, 4500);
      list.dispatchEvent(new Event("scroll"));
      expect(screen.queryByTestId("scroll-to-bottom")).toBeNull();

      // Older rows PREPEND above the viewport: scrollHeight grows, scrollTop is
      // unchanged. The scroll event this fires shows a huge distance-to-tail, but
      // scrollTop did NOT decrease → the follow state must NOT flip (#168), so the
      // button stays hidden. Were the guard removed, distance>threshold would
      // surface the button here.
      Object.defineProperty(list, "scrollHeight", { value: 8000, configurable: true });
      list.dispatchEvent(new Event("scroll")); // distance 8000-4500-500 = 3000 > 50, but 4500 !< 4500
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      expect(screen.queryByTestId("scroll-to-bottom")).toBeNull();
    });
  });

  // #608 step 4 (characterization for the applier funnel) — the POST-AWAIT
  // loadMore preserve (W6). When older rows PREPEND (scrollHeight grows),
  // scrollTop shifts by the growth so the reader's on-screen row stays fixed:
  // `newScrollHeight - oldScrollHeight + oldScrollTop`. Pinned in jsdom over
  // defineProperty'd geometry (the e2e twins are cp14-b2 +
  // issue230-wheel-underfill-loadmore); this locks the height-delta math
  // observably BEFORE the applier extracts it into the distinct post-await
  // `applyPrependPreserve` entrypoint. Asserts CURRENT behavior.
  describe("#608 — loadMore preserve restores position via the prepend height delta", () => {
    let origScrollIntoView: typeof Element.prototype.scrollIntoView;
    beforeEach(() => {
      // The tail-follow fallback is `scrollTop = scrollHeight` ONLY when
      // scrollIntoView is absent (jsdom's default). Stub it as a no-op so the
      // mount tail-follow authority never touches scrollTop — isolating the W6
      // height-delta restore under test (else the mount rAF×2 tail overwrites
      // the restore with scrollHeight, since followMode defaults true).
      origScrollIntoView = Element.prototype.scrollIntoView;
      Element.prototype.scrollIntoView = vi.fn();
    });
    afterEach(() => {
      Element.prototype.scrollIntoView = origScrollIntoView;
    });

    it("shifts scrollTop by the prepend height growth, preserving the reader's row", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;

      // Near the top (scrollTop 40 <= LOAD_MORE_THRESHOLD_PX 200) so onScroll
      // fires maybeLoadOlder; overflowing so distance is large (no tail flip,
      // and 40 is not a decrease from lastScrollTop 0 → followMode untouched).
      Object.defineProperty(list, "clientHeight", { value: 300, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 40, writable: true, configurable: true });
      Object.defineProperty(list, "scrollHeight", { value: 1000, configurable: true });

      // loadMore drives the #1094 commit seam AND simulates the prepend
      // (scrollHeight 1000 → 1500). The arithmetic pinned here is unchanged by
      // #1094 — only its transport moved: the geometry used to be read by the
      // pane before the call and spent in a `.then()`, and is now read at the
      // seam's open edge and spent at its close edge. Nothing moves during
      // this fetch, so the two readings coincide and the expected px is the
      // same 540 it always was. (What #1094 changes is the case where they do
      // NOT coincide — see the describe below.)
      vi.mocked(loadMore).mockImplementationOnce((_slug, _name, aroundCommit) => {
        const committed = aroundCommit();
        Object.defineProperty(list, "scrollHeight", { value: 1500, configurable: true });
        committed?.();
        return Promise.resolve();
      });

      list.dispatchEvent(new Event("scroll"));

      // Restore: 1500 - 1000 + 40 = 540 (the reader's row held).
      await waitFor(() => expect(list.scrollTop).toBe(540));
    });
  });

  // #1094 — the preserve is bound to the COMMIT, not to the verb.
  //
  // The pane used to read (scrollHeight, scrollTop) BEFORE calling `loadMore`
  // and spend them in the returned promise's `.then()`. Both numbers are live
  // DOM geometry and the fetch is a network round trip, so everything that
  // happens in between moves them under the snapshot: the operator carries on
  // scrolling upward past the threshold that armed the fetch, and live rows
  // keep appending at the tail. The restore then aims at where the reader WAS
  // when the gesture crossed 200px, not where they are — and the pane visibly
  // shifts under them, which is the field report on the operator's own
  // scroll-to-top path ("salire e ripescare messaggi vecchi smuove tutto
  // l'elenco", 2026-08-23).
  //
  // The two cases below are the two axes of that: WHICH geometry is spent, and
  // WHEN it is spent. Both fail on the pre-#1094 shape.
  describe("#1094 — the prepend preserve reads the geometry at the commit", () => {
    let origScrollIntoView: typeof Element.prototype.scrollIntoView;
    beforeEach(() => {
      // Same isolation as the #608 block above: stub scrollIntoView so the
      // mount tail-follow never touches scrollTop and the only write under
      // test is the preserve.
      origScrollIntoView = Element.prototype.scrollIntoView;
      Element.prototype.scrollIntoView = vi.fn();
    });
    afterEach(() => {
      Element.prototype.scrollIntoView = origScrollIntoView;
    });

    it("ignores the pre-fetch snapshot when the pane moved during the fetch", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;

      // The gesture that arms the fetch: scrollTop 40 (<= 200), height 1000.
      Object.defineProperty(list, "clientHeight", { value: 300, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 40, writable: true, configurable: true });
      Object.defineProperty(list, "scrollHeight", { value: 1000, configurable: true });

      vi.mocked(loadMore).mockImplementationOnce((_slug, _name, aroundCommit) => {
        // …and this is the fetch. The operator keeps flicking upward and lands
        // on the very top (40 → 0), and one live row arrives at the tail
        // (1000 → 1120). Neither is visible to a snapshot taken before the
        // call, and BOTH are terms in the restore.
        list.scrollTop = 0;
        Object.defineProperty(list, "scrollHeight", { value: 1120, configurable: true });

        const committed = aroundCommit();
        Object.defineProperty(list, "scrollHeight", { value: 1620, configurable: true });
        committed?.();
        return Promise.resolve();
      });

      list.dispatchEvent(new Event("scroll"));

      // Only the 500px the PREPEND added is compensated, onto where the reader
      // actually is: 1620 - 1120 + 0 = 500. The pre-fetch snapshot would have
      // answered 1620 - 1000 + 40 = 660 — 160px of pane yanked out from under
      // them, of which 120 is a live append the prepend never caused.
      await waitFor(() => expect(list.scrollTop).toBe(500));
    });

    it("has already compensated by the time the verb resolves", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;

      Object.defineProperty(list, "clientHeight", { value: 300, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 40, writable: true, configurable: true });
      Object.defineProperty(list, "scrollHeight", { value: 1000, configurable: true });

      // The verb commits the prepend, then keeps going — the store's own
      // `loadMore` has bookkeeping after its merge, and a future one may grow
      // more. A restore chained to the RESOLUTION inherits however many awaits
      // that turns out to be; a restore chained to the commit inherits none.
      // Here the resolution is deferred by a whole macrotask, which is a frame
      // the browser is free to paint with the content shifted and scrollTop
      // untouched.
      vi.mocked(loadMore).mockImplementationOnce((_slug, _name, aroundCommit) => {
        const committed = aroundCommit();
        Object.defineProperty(list, "scrollHeight", { value: 1500, configurable: true });
        committed?.();
        return new Promise<void>((resolve) => setTimeout(resolve, 0));
      });

      list.dispatchEvent(new Event("scroll"));

      // NOT awaited: the assertion is that the write already happened, in the
      // same task as the mutation. `await waitFor` here would pass on the old
      // shape too — it is exactly the frame this issue is about.
      expect(list.scrollTop).toBe(540);
    });
  });

  // issue 2803 — a position written while a finger or a coasting scroll moves
  // the pane does not hold on iOS, so the store is told when the pane is still.
  // jsdom sends no `scrollend` of its own: each case sends what the browser would.
  describe("issue 2803 — the pane says when it is at rest", () => {
    const touch = (on: HTMLElement, type: string, finger: number): void => {
      const e = new Event(type, { bubbles: true, cancelable: true });
      const point = { identifier: finger, clientY: 100 };
      Object.defineProperty(e, "touches", { value: type === "touchend" ? [] : [point] });
      Object.defineProperty(e, "changedTouches", { value: [point] });
      on.dispatchEvent(e);
    };

    // Scrolls to the top band of an overflowing pane, by a flick that is still
    // coasting or by something else than a finger, and answers `paneAtRest`.
    const armed = (by: "flick" | "wheel") => {
      setScrollback({ "freenode #grappa": fixture });
      const view = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      Object.defineProperty(list, "clientHeight", { value: 300, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 40, writable: true, configurable: true });
      Object.defineProperty(list, "scrollHeight", { value: 1000, configurable: true });
      vi.mocked(loadMore).mockClear();
      if (by === "flick") {
        touch(list, "touchstart", 1);
        touch(list, "touchmove", 1);
        touch(list, "touchend", 1);
      }
      list.dispatchEvent(new Event("scroll"));
      const paneAtRest = vi.mocked(loadMore).mock.calls[0]?.[3];
      if (!paneAtRest) throw new Error("the scroll to the top asked for no page");
      const rested = async (): Promise<() => boolean> => {
        let done = false;
        void paneAtRest().then(() => {
          done = true;
        });
        await Promise.resolve();
        return () => done;
      };
      const flush = (): Promise<void> => Promise.resolve();
      return { list, view, rested, flush };
    };

    it("waits for the end of the scroll", async () => {
      const { list, rested, flush } = armed("flick");
      const done = await rested();
      expect(done()).toBe(false);

      list.dispatchEvent(new Event("scrollend"));
      await flush();
      expect(done()).toBe(true);
    });

    it("does not wait for a scroll no finger began", async () => {
      // A wheel or a key keeps what is written. A scroll made by the layout has
      // no `scrollend` in Chromium and Firefox: nothing would end this wait.
      const { rested } = armed("wheel");
      expect((await rested())()).toBe(true);
    });

    it("waits for the last finger to lift, also when the scroll has ended", async () => {
      const { list, rested, flush } = armed("flick");
      touch(list, "touchstart", 1);
      touch(list, "touchstart", 2);
      list.dispatchEvent(new Event("scrollend"));
      const done = await rested();
      expect(done()).toBe(false);

      touch(list, "touchend", 1);
      await flush();
      expect(done()).toBe(false);

      touch(list, "touchend", 2);
      await flush();
      expect(done()).toBe(true);
    });

    it("hears the finger lift when the row it touched has left the DOM", async () => {
      // A re-render under the finger: the browser still sends `touchend` to the
      // row the touch began on, and from there it no longer bubbles to the pane.
      const { list, rested, flush } = armed("flick");
      const row = list.querySelector<HTMLElement>("[data-msg-id]");
      if (!row) throw new Error("no row in the pane");
      touch(row, "touchstart", 1);
      list.dispatchEvent(new Event("scrollend"));
      const done = await rested();
      row.remove();
      expect(done()).toBe(false);

      touch(row, "touchend", 1);
      await flush();
      expect(done()).toBe(true);
    });

    it("does not wait on a pane with nothing to scroll", async () => {
      // `touch-action: none` there: the finger moves nothing (#230).
      const { list, rested } = armed("flick");
      touch(list, "touchstart", 1);
      Object.defineProperty(list, "scrollHeight", { value: 300, configurable: true });
      expect((await rested())()).toBe(true);
    });

    it("ends the wait when the pane goes away", async () => {
      const { view, rested, flush } = armed("flick");
      const done = await rested();
      view.unmount();
      await flush();
      expect(done()).toBe(true);
    });

    it("ends the wait when the pane turns to another window", async () => {
      setScrollback({ "freenode #grappa": fixture, "freenode #other": fixture });
      const [channel, setChannel] = createSignal("#grappa");
      render(() => (
        <ScrollbackPane networkSlug="freenode" channelName={channel()} kind="channel" />
      ));
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      Object.defineProperty(list, "clientHeight", { value: 300, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 40, writable: true, configurable: true });
      Object.defineProperty(list, "scrollHeight", { value: 1000, configurable: true });
      list.scrollTo = vi.fn(); // jsdom has none, and a window switch calls it
      vi.mocked(loadMore).mockClear();
      touch(list, "touchstart", 1);
      list.dispatchEvent(new Event("scroll"));
      let done = false;
      void vi
        .mocked(loadMore)
        .mock.calls[0]?.[3]()
        .then(() => {
          done = true;
        });
      await Promise.resolve();
      expect(done).toBe(false);

      setChannel("#other");
      await Promise.resolve();
      expect(done).toBe(true);
    });
  });

  // #1094 second half — the loading affordance. `ScrollbackPane` had no
  // loading state at all on this path; the reader stared at a frozen pane for
  // the length of the fetch with nothing to say a fetch was happening.
  describe("#1094 — the older-page fetch has a loading affordance", () => {
    it("shows it while the older page is in flight and drops it when the rows land", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);

      expect(screen.queryByTestId("scrollback-loading-older")).toBeNull();

      setLoadingOlder({ "freenode #grappa": true });
      await waitFor(() => expect(screen.queryByTestId("scrollback-loading-older")).not.toBeNull());

      setLoadingOlder({ "freenode #grappa": false });
      await waitFor(() => expect(screen.queryByTestId("scrollback-loading-older")).toBeNull());
    });

    it("shows it only for the window doing the fetching", async () => {
      setScrollback({ "freenode #grappa": fixture, "freenode #other": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);

      setLoadingOlder({ "freenode #other": true });
      await waitFor(() => expect(screen.queryByTestId("scrollback-loading-older")).toBeNull());
    });

    it("keeps the affordance OUT of the scroll container", async () => {
      // The decision this pins (see DESIGN_NOTES 2026-08-24): the spinner
      // floats over the pane instead of occupying a slot above the first row.
      // An in-flow slot is a second height change on the exact quantity
      // `applyPrependPreserve` compensates — one at mount (uncompensated by
      // anything, so the cure would open a new jump at t=0) and one at unmount
      // that has to land in the same flush as the prepend or leave a residue.
      // Containment is what makes that structurally impossible: an element
      // outside `.scrollback` cannot be in its `scrollHeight`. The pane made
      // the same call for the #133 WHOIS/WHOWAS/LUSERS cards, for the same
      // reason and after paying for the in-flow version once.
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      setLoadingOlder({ "freenode #grappa": true });

      const affordance = await waitFor(() => screen.getByTestId("scrollback-loading-older"));
      const list = screen.getByTestId("scrollback");
      expect(list.contains(affordance)).toBe(false);
    });
  });

  // #608 step 3 (characterization for the applier funnel) — the W9 smooth-scroll
  // interrupt. The mention-jump is the ONE animated scroll in this pane; a
  // channel switch must cancel any in-flight animation (the shared `.scrollback`
  // DOM survives the row swap, so a live animation would race the arriving
  // pane's activation). The cancel is a `scrollTo` to the CURRENT offset — an
  // instant scroll instruction that stops the native smooth animation without
  // moving. Pinned here BEFORE the applier extracts it into `interruptSmoothScroll`.
  describe("#608 — key switch interrupts an in-flight smooth scroll (W9)", () => {
    it("calls scrollTo to the current offset on a channel switch", async () => {
      const scrollToSpy = vi.fn();
      const [chan, setChan] = createSignal("#a");
      setScrollback({ "freenode #a": fixture, "freenode #b": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName={chan()} kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      // jsdom leaves scrollTo undefined; assign a spy on this instance (the
      // .scrollback node is stable across the non-keyed channel↔query switch).
      list.scrollTo = scrollToSpy;
      Object.defineProperty(list, "scrollTop", { value: 123, writable: true, configurable: true });
      scrollToSpy.mockClear();

      // Switch channels → key() changes → the interrupt (a deferred on(key)
      // effect) fires synchronously, reading the current scrollTop.
      setChan("#b");
      await Promise.resolve();

      expect(scrollToSpy).toHaveBeenCalledWith({ top: 123 });
    });
  });

  // #608 step 3 (characterization for the applier funnel) — the W8 mention-jump.
  // Tapping the floating button when a mention sits below the fold smooth-scrolls
  // the anchor into view (`scrollIntoView({behavior:"smooth", block:"center"})`)
  // instead of jumping to the tail. Pinned here BEFORE the applier routes it
  // through a `mention-jump` one-shot intent. jsdom has no layout, so the mention
  // row's offsetTop is faked (readMentionGeom reads offsetTop) — the REAL
  // mentionsBelowViewport / mentionJumpTargetId then classify it below the fold,
  // no shared-mock swap needed.
  describe("#608 — mention-jump smooth-scrolls the anchor (W8)", () => {
    it("smooth-scrolls the mention anchor into view on a tap with a mention below", async () => {
      setUserNick("vjt");
      // A peer privmsg mentioning "vjt" gets .scrollback-mention; it is the LAST
      // row, so mentionJumpTargetId returns its own id (anchor = the mention row).
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "hi",
            meta: {},
          },
          {
            id: 2,
            network: "freenode",
            channel: "#grappa",
            server_time: 2,
            kind: "privmsg",
            sender: "bob",
            body: "hey vjt",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;

      // Overflowing; the mention row (id 2) sits far below the fold (offsetTop
      // 1500 >> viewportBottom). scrollTop starts at 400 for the scroll-up below.
      Object.defineProperty(list, "clientHeight", { value: 100, configurable: true });
      Object.defineProperty(list, "scrollHeight", { value: 2000, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 400, writable: true, configurable: true });
      const mentionRow = list.querySelector<HTMLElement>('.scrollback-line[data-msg-id="2"]');
      if (mentionRow === null) throw new Error("mention row not rendered");
      Object.defineProperty(mentionRow, "offsetTop", { value: 1500, configurable: true });
      const scrollIntoViewSpy = vi.fn();
      mentionRow.scrollIntoView = scrollIntoViewSpy;

      // Scroll DOWN (establishes lastScrollTop) then UP → atBottomNow false, so
      // the floating button renders. followMode also flips false, so the mount
      // tail-follow bails (never touches the spied row).
      list.dispatchEvent(new Event("scroll"));
      list.scrollTop = 200;
      list.dispatchEvent(new Event("scroll"));
      await waitFor(() => expect(screen.queryByTestId("scroll-to-bottom")).not.toBeNull());
      scrollIntoViewSpy.mockClear();

      // Tap the button → mention path: viewportBottom = 200+100 = 300, the
      // mention (offsetTop 1500) is below it → smooth-scroll the anchor.
      screen.getByTestId("scroll-to-bottom").click();

      expect(scrollIntoViewSpy).toHaveBeenCalledWith({ behavior: "smooth", block: "center" });
    });
  });

  // issue 2091 — a PROGRAMMATIC scroll must not be read as paging intent.
  //
  // The defect is an asymmetry inside ONE `onScroll` body: the cursor-settle
  // block is gated on recent operator input (`lastInputEventAtMs`), while the
  // two blocks that FETCH — `maybeLoadOlder()` and the `loadNewer` forward
  // pager under `distance <= LOAD_MORE_THRESHOLD_PX` — are not. A smooth
  // mention-jump emits one native `scroll` per animation frame, so every frame
  // that lands inside a threshold band calls a pager with no operator behind it.
  //
  // The band is what bounds the cost, which is why these cases drive the
  // animation ACROSS it rather than asserting a total: an anchor mid-buffer
  // never crosses one and was never expensive. The pos ctrl is the other half —
  // the cure must gate on WHO scrolled, never on the thresholds themselves, so
  // the identical frame sequence with an operator behind it must still page.
  describe("issue 2091 — a programmatic jump does not drive the scroll pager", () => {
    const ROWS = 400;
    const SCROLL_HEIGHT = 4000;
    let origScrollIntoView: typeof Element.prototype.scrollIntoView;

    beforeEach(() => {
      origScrollIntoView = Element.prototype.scrollIntoView;
    });
    afterEach(() => {
      Element.prototype.scrollIntoView = origScrollIntoView;
    });

    const seedRows = (n: number): ScrollbackMessage[] =>
      Array.from({ length: n }, (_, i) => ({
        id: i + 1,
        network: "freenode",
        channel: "#grappa",
        server_time: i + 1,
        kind: "privmsg" as const,
        // The second-to-last row mentions the own nick, so the #360 msg+1
        // anchoring has a row AFTER it to anchor on (its real shape).
        sender: i === n - 2 ? "bob" : "alice",
        body: i === n - 2 ? "hey vjt" : "filler",
        meta: {},
      }));

    // A real browser emits ONE native `scroll` per animation frame; jsdom emits
    // none. Replaying the frames by hand is what puts the animation's re-entry
    // into `onScroll` under test at all.
    const animate = (list: HTMLDivElement, from: number, to: number, frames: number): void => {
      for (let f = 1; f <= frames; f++) {
        list.scrollTop = Math.round(from + ((to - from) * f) / frames);
        list.dispatchEvent(new Event("scroll"));
      }
    };

    // Overflowing pane, scrolled up (so the floating button renders), with the
    // mention below the fold and its anchor near the LOADED tail — the #156
    // shape, where the forward pager's band actually sits.
    const mountScrolledUp = async (startTop: number): Promise<HTMLDivElement> => {
      setUserNick("vjt");
      setScrollback({ "freenode #grappa": seedRows(ROWS) });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      Object.defineProperty(list, "clientHeight", { value: 100, configurable: true });
      Object.defineProperty(list, "scrollHeight", { value: SCROLL_HEIGHT, configurable: true });
      Object.defineProperty(list, "scrollTop", {
        value: startTop + 50,
        writable: true,
        configurable: true,
      });
      const mention = list.querySelector<HTMLElement>(
        `.scrollback-line[data-msg-id="${ROWS - 1}"]`,
      );
      const anchor = list.querySelector<HTMLElement>(`.scrollback-line[data-msg-id="${ROWS}"]`);
      if (mention === null || anchor === null) throw new Error("mention rows not rendered");
      Object.defineProperty(mention, "offsetTop", { value: 3800, configurable: true });
      Object.defineProperty(anchor, "offsetTop", { value: 3810, configurable: true });
      // Scroll DOWN (establishes lastScrollTop) then UP → the button renders.
      list.dispatchEvent(new Event("scroll"));
      list.scrollTop = startTop;
      list.dispatchEvent(new Event("scroll"));
      await waitFor(() => expect(screen.queryByTestId("scroll-to-bottom")).not.toBeNull());
      return list;
    };

    it("does not forward-page while the mention-jump animation sweeps the tail band", async () => {
      const list = await mountScrolledUp(1000);
      vi.mocked(loadMore).mockClear();
      vi.mocked(loadNewer).mockClear();
      Element.prototype.scrollIntoView = () => {
        animate(list, 1000, SCROLL_HEIGHT - 100, 60);
      };

      screen.getByTestId("scroll-to-bottom").click();

      expect(vi.mocked(loadNewer)).not.toHaveBeenCalled();
      expect(vi.mocked(loadMore)).not.toHaveBeenCalled();
    });

    // The OTHER pager. A jump that begins near the top of the buffer sweeps the
    // scroll-to-top band on its first frames, so the backfill needs the same
    // gate — without this case that leg of the cure ships untested.
    it("does not backfill while the animation leaves the scroll-to-top band", async () => {
      const list = await mountScrolledUp(100);
      vi.mocked(loadMore).mockClear();
      Element.prototype.scrollIntoView = () => {
        animate(list, 100, SCROLL_HEIGHT - 100, 60);
      };

      screen.getByTestId("scroll-to-bottom").click();

      expect(vi.mocked(loadMore)).not.toHaveBeenCalled();
    });

    it("still backfills when a HUMAN scrolls into the scroll-to-top band", async () => {
      const list = await mountScrolledUp(1000);
      vi.mocked(loadMore).mockClear();

      list.dispatchEvent(new WheelEvent("wheel", { deltaY: -120 }));
      animate(list, 1000, 0, 30);

      expect(vi.mocked(loadMore)).toHaveBeenCalled();
    });

    it("still forward-pages when a HUMAN scrolls through the same band", async () => {
      const list = await mountScrolledUp(1000);
      vi.mocked(loadMore).mockClear();
      vi.mocked(loadNewer).mockClear();

      // The operator's own wheel stamps `lastInputEventAtMs`; the frames that
      // follow are the SAME ones the animation replays above.
      list.dispatchEvent(new WheelEvent("wheel", { deltaY: 120 }));
      animate(list, 1000, SCROLL_HEIGHT - 100, 60);

      expect(vi.mocked(loadNewer)).toHaveBeenCalled();
    });

    it("resumes paging when the operator takes over mid-animation", async () => {
      const list = await mountScrolledUp(1000);
      vi.mocked(loadNewer).mockClear();
      Element.prototype.scrollIntoView = () => {
        // Half the animation, then the operator grabs the pane and drives the
        // rest themselves — from there on the pager is theirs again.
        animate(list, 1000, 3400, 30);
        list.dispatchEvent(new WheelEvent("wheel", { deltaY: 120 }));
        animate(list, 3400, SCROLL_HEIGHT - 100, 30);
      };

      screen.getByTestId("scroll-to-bottom").click();

      expect(vi.mocked(loadNewer)).toHaveBeenCalled();
    });
  });

  // #608 step 3 (characterization for the applier funnel) — the W2/W3
  // `scrollToActivation` CALL-SITES (cold-mount, channel switch, visibility-
  // return, resize). They are about to be routed through a thin
  // `applyActivation(mode, withHide)` entrypoint that resolves the
  // overlay-freeze ▸ activation precedence via `resolveIntent` and delegates to
  // `scrollToActivation` ONLY when the activation kind wins — behaviour-identical
  // because `scrollToActivation` already bails on `isOverlayFrozen()` (so the
  // overlay-freeze-wins branch is the same no-op either way). These pin the
  // CURRENT call-site behaviour observably BEFORE the extraction:
  //   * a channel switch still scrolls the ARRIVING pane — isolable: #a and #b
  //     have the same row count, so `rows().length` is unchanged and the
  //     length-effect does NOT fire; only the key-effect activation can move it.
  //   * a cold mount into an unread window still jumps to the frozen divider
  //     (the #168 marker branch — `block: "start"`), EXACT.
  // The frozen-no-op HALF is already locked by the #219-general resize cases
  // (`a resize WHILE a covering overlay is open does NOT snap to the tail`),
  // which post-refactor exercise `applyActivation`'s overlay-freeze gate.
  describe("#608 — activation call-sites fire the activation scroll (W2/W3)", () => {
    let scrollIntoViewSpy: ReturnType<typeof vi.fn>;
    beforeEach(() => {
      scrollIntoViewSpy = vi.fn();
      // biome-ignore lint/suspicious/noExplicitAny: jsdom Element type compat
      (Element.prototype as any).scrollIntoView = scrollIntoViewSpy;
    });
    // rAF drain — scrollToActivation schedules its scroll inside a double-rAF
    // (geometry-after-layout idiom); mirrors the #219-general block's helper.
    const flushRaf = async (): Promise<void> => {
      await new Promise((r) =>
        requestAnimationFrame(() => requestAnimationFrame(() => r(undefined))),
      );
    };

    it("a channel switch fires the arriving pane's activation tail scroll", async () => {
      const [chan, setChan] = createSignal("#a");
      setScrollback({ "freenode #a": fixture, "freenode #b": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName={chan()} kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      // jsdom leaves scrollTo undefined; the W9 key-change interrupt effect
      // (interruptSmoothScroll) calls it on the switch. Stub a no-op so the
      // switch completes (the .scrollback node is stable across the switch).
      list.scrollTo = vi.fn();
      await flushRaf();
      // #b has the SAME row count as #a → rows().length unchanged → the
      // length-effect does NOT fire; only the key-effect activation moves the
      // arriving pane. Isolates the W2/W3 call-site from the length-effect funnel.
      scrollIntoViewSpy.mockClear();

      setChan("#b");
      await flushRaf();

      // No cursor on #b → no divider → the marker-or-tail activation tails.
      expect(scrollIntoViewSpy).toHaveBeenCalledWith({ block: "end" });
    });

    it("a cold mount into an unread window jumps to the frozen divider (#168 marker branch)", async () => {
      // Cursor mid-list (id 1) → ids 2,3 unread → the rows() memo injects the
      // divider, and the cold-mount marker-or-tail activation scrolls to it
      // (block: "start"), NOT the tail.
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await flushRaf();

      expect(scrollIntoViewSpy).toHaveBeenCalledWith({ block: "start" });
    });

    // issue 2377 — the deferred leg of a marker activation must re-check the
    // latch it was scheduled under. An own send REVOKES the activation
    // (`setMarkerActivationPending(false)` + follow armed), but a leg already
    // queued in the rAF×2 still ran, jumped to the divider and — the divider
    // being far from the tail — turned `followMode` off, so the echo that
    // landed next was not followed and the sent row stayed under the compose.
    // Measured in e2e (`issue2031-…` iPhone, 1 of 2): ONE write after the send,
    // `scrollIntoView({block:"start"})` at +39ms, pane parked 91px short.
    it("an own send inside the activation's rAF×2 revokes the divider jump, and the echo is followed (issue 2377)", async () => {
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      // Pre-state: the divider is rendered, so the queued leg HAS a node to
      // jump to — the jump is withheld by the revocation, not by its absence.
      expect(screen.queryByTestId("unread-marker")).not.toBeNull();
      Object.defineProperty(list, "scrollHeight", { value: 5000, configurable: true });
      Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 100, writable: true, configurable: true });

      // Enter pressed while the cold-mount activation's rAF×2 is still queued.
      pushOwnSendSubmitted("freenode #grappa");
      await Promise.resolve();
      await flushRaf();

      expect(scrollIntoViewSpy).not.toHaveBeenCalledWith({ block: "start" });
      scrollIntoViewSpy.mockClear();

      // The echo lands and lays out: follow survived, so the applier tails.
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      setScrollback({
        "freenode #grappa": [
          ...fixture,
          { ...proto, id: 4, server_time: 1_700_000_003_000, sender: "vjt", body: "my echo" },
        ],
      });
      Object.defineProperty(list, "scrollHeight", { value: 5200, configurable: true });
      Object.defineProperty(list.lastElementChild as HTMLElement, "offsetHeight", {
        value: 20,
        configurable: true,
      });
      await flushRaf();
      await flushRaf();
      expect(scrollIntoViewSpy).toHaveBeenCalledWith({ block: "end" });
    });

    // #1229 — the content-change gate and the deferred write read the divider
    // TWO FRAMES apart. When ONE rows change both admits the marker-activation
    // intent and arms far-behind — which is exactly what crossing the unread
    // ceiling does — the divider is suppressed (`injectMarker`, the
    // `farBehindByChannel` conjunct) before the deferred leg runs, so
    // "marker-or-tail" finds no node and falls to the TAIL, yanking a reader who
    // was parked in their history and re-arming follow-mode. Measured in CI on
    // this spec's e2e twin: scrollTop 1324 → 1078 (the sync leg, divider still
    // mounted) → 4954 (the deferred leg, tail), while only one row of 23px had
    // left the list. Entering far-behind promises the reader "you stay where you
    // are, here is jump-back"; the pane must not contradict the affordance it
    // just rendered, so the intent is denied rather than re-aimed.
    it("a rows change that arms far-behind fires NO activation scroll (#1229)", async () => {
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      await flushRaf();
      // Pre-state, asserted rather than assumed: the divider IS mounted (so the
      // gate has a node to admit the intent on) and the latch is still armed —
      // nothing here is operator input or an own send.
      expect(screen.queryByTestId("unread-marker")).not.toBeNull();

      // The reader scrolls UP into their history: followMode goes false, so a
      // tail-follow intent cannot be what moves the pane below.
      Object.defineProperty(list, "scrollHeight", { value: 5000, configurable: true });
      Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 400, writable: true, configurable: true });
      list.dispatchEvent(new Event("scroll"));
      list.scrollTop = 100;
      list.dispatchEvent(new Event("scroll"));
      await waitFor(() => expect(screen.queryByTestId("scroll-to-bottom")).not.toBeNull());
      await flushRaf();
      scrollIntoViewSpy.mockClear();

      // Crossing the ceiling: one row lands AND the window enters far-behind in
      // the same commit.
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      // ONE flush, mirroring the store: `appendPageToScrollback` publishes the
      // pruned rows and the far-behind flag inside a single `batch`, pinned by
      // "publishes the pruned rows and the far-behind flag in ONE flush" in
      // scrollback.test.ts. Two separate writes here would drive the pane
      // through a state the store cannot produce.
      batch(() => {
        setScrollback({
          "freenode #grappa": [
            ...fixture,
            { ...proto, id: 4, server_time: 1_700_000_003_000, sender: "peer", body: "crossing" },
          ],
        });
        setFarBehind({ "freenode #grappa": { missed: 201, resumeFrom: 1 } });
      });
      await flushRaf();

      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
    });
  });

  // #608 STEP 5 (RED-GREEN behaviour change) — the SEND submit path ARMS the
  // follow INTENT; it does NOT synchronously scroll to a non-existent node. The
  // WS echo row is not in the DOM at submit (scrollback.ts publishes
  // ownSendSubmitted SYNC before the POST — no optimistic append), so the old
  // scrollToBottom() read PRE-append geometry and scrolled to the STALE tail
  // (the #608 §5 off-by-one). Reshaped: submit sets followMode via nextFollowMode
  // "send" (+ releases the marker latch); the applier tail-follows when the echo
  // row mounts. followMode/atBottomNow first DIVERGE here — followMode is armed at
  // submit; atBottomNow only flips once the echo lays out. e2e twin:
  // issue580-send-snap-independent-of-post (asserts the end-state snap after the
  // WS echo, which this reshape preserves — the follow-arm is independent of the
  // POST, the tail fires on the WS echo).
  describe("#608 — send arms followMode without scrolling the pre-echo tail (STEP 5)", () => {
    let origScrollIntoView: typeof Element.prototype.scrollIntoView;
    let scrollIntoViewSpy: ReturnType<typeof vi.fn>;
    beforeEach(() => {
      origScrollIntoView = Element.prototype.scrollIntoView;
      scrollIntoViewSpy = vi.fn();
      // biome-ignore lint/suspicious/noExplicitAny: jsdom Element type compat
      (Element.prototype as any).scrollIntoView = scrollIntoViewSpy;
    });
    afterEach(() => {
      Element.prototype.scrollIntoView = origScrollIntoView;
    });
    const overflowing = (list: HTMLDivElement, scrollTop: number): void => {
      Object.defineProperty(list, "scrollHeight", { value: 5000, configurable: true });
      Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
      Object.defineProperty(list, "scrollTop", {
        value: scrollTop,
        writable: true,
        configurable: true,
      });
    };
    const flushRaf = async (): Promise<void> => {
      await new Promise((r) =>
        requestAnimationFrame(() => requestAnimationFrame(() => r(undefined))),
      );
    };

    it("submit does NOT scroll the stale pre-echo tail; it arms followMode so the applier tails when the echo mounts", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;

      // Operator scrolls UP → followMode flips false (scroll DOWN then UP; the
      // #168 guard: followMode leaves the tail only when scrollTop DECREASES).
      overflowing(list, 400);
      list.dispatchEvent(new Event("scroll"));
      list.scrollTop = 100;
      list.dispatchEvent(new Event("scroll"));
      await waitFor(() => expect(screen.queryByTestId("scroll-to-bottom")).not.toBeNull());
      await flushRaf();
      scrollIntoViewSpy.mockClear();

      // SUBMIT — no echo row appended yet (WS-driven render; ownSendSubmitted is
      // published SYNC before the POST in production).
      pushOwnSendSubmitted("freenode #grappa");
      await Promise.resolve();
      await flushRaf();

      // Reshaped: no scroll to the stale tail at submit. (RED pre-reshape: the
      // submit effect's scrollToBottom() fired scrollIntoView on the OLD tail.)
      expect(scrollIntoViewSpy).not.toHaveBeenCalled();

      // The WS echo lands (rows 3 → 4) AND lays out (the extent grows + the new
      // tail row gains a box). followMode was ARMED at submit, so the applier's
      // length-effect tail-follows once the measured settle holds (#608 STEP 6).
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      setScrollback({
        "freenode #grappa": [
          ...fixture,
          { ...proto, id: 4, server_time: 1_700_000_003_000, sender: "vjt", body: "my echo" },
        ],
      });
      Object.defineProperty(list, "scrollHeight", { value: 5200, configurable: true });
      Object.defineProperty(list.lastElementChild as HTMLElement, "offsetHeight", {
        value: 20,
        configurable: true,
      });
      await flushRaf();
      expect(scrollIntoViewSpy).toHaveBeenCalledWith({ block: "end" });
    });
  });

  // #608 STEP 5b (characterization for the gesture migration) — the explicit
  // scroll-to-bottom GESTURE (floating button / #243 re-tap) performs an INSTANT
  // tail scrollIntoView. It is about to be routed through an operator-tail applier
  // intent (the write moved into `dispatchScrollWrite` so no raw scrollIntoView
  // lives OUTSIDE the applier surface). This pins the CURRENT sync tail write
  // observably BEFORE the extraction; behaviour-identical (mirrors the W8
  // mention-jump migration — a single-intent one-shot, fired unconditionally).
  // Driven via the #243 re-tap command — the SAME `scrollToBottomGesture` the
  // floating button's onClick invokes (jsdom's zero-geometry keeps the button
  // unmounted, so the command is the harness for the shared gesture).
  describe("#608 — scroll-to-bottom gesture performs an operator-tail write (STEP 5b)", () => {
    let origScrollIntoView: typeof Element.prototype.scrollIntoView;
    let scrollIntoViewSpy: ReturnType<typeof vi.fn>;
    beforeEach(() => {
      origScrollIntoView = Element.prototype.scrollIntoView;
      scrollIntoViewSpy = vi.fn();
      // biome-ignore lint/suspicious/noExplicitAny: jsdom Element type compat
      (Element.prototype as any).scrollIntoView = scrollIntoViewSpy;
    });
    afterEach(() => {
      Element.prototype.scrollIntoView = origScrollIntoView;
    });

    it("the #243 re-tap gesture instant-scrolls the tail into view", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await waitFor(() => expect(screen.getAllByTestId("scrollback-line")).toHaveLength(3));
      // Drain the mount tail-follow so only the gesture's write is observed.
      await new Promise((r) =>
        requestAnimationFrame(() => requestAnimationFrame(() => r(undefined))),
      );
      scrollIntoViewSpy.mockClear();

      // THE GESTURE — the #243 re-tap command the floating button's onClick shares.
      requestScrollToBottom();
      await Promise.resolve();

      expect(scrollIntoViewSpy).toHaveBeenCalledWith({ block: "end" });
    });
  });

  // #2031 — the tail write's SECOND step, which has no other coverage anywhere.
  //
  // `scrollIntoView({block:"end"})` aligns the tail ROW's bottom with the
  // scrollport's bottom EDGE and leaves the scroller's own `padding-bottom`
  // unscrolled, so the pane stops ~7px short of its tail and the just-sent row
  // sits flush against the edge with a fraction of a pixel clipped. The cure
  // finishes the write against `scrollHeight - clientHeight`.
  //
  // Why this belongs in jsdom and not only in the e2e: the e2e measures the
  // OUTCOME in a real layout, but it cannot construct the one input that makes
  // the down-only guard matter — a `scrollHeight` read that is STALE, which is
  // the UX-8(a3) condition the native walk exists to survive. Here that input is
  // just a `defineProperty`. Without these two, the guard is an untested branch.
  //
  // The whole jsdom suite is otherwise blind to the top-up: `scrollHeight` and
  // `clientHeight` both default to 0, so `max` is 0 and the write never fires
  // unless a test defines geometry BEFORE the tail write — measured, which is
  // why the W6 loadMore-preserve block above (which defines its geometry after
  // `render`) is untouched by this change.
  describe("#2031 — the tail write finishes at the scroller's own maximum", () => {
    let origScrollIntoView: typeof Element.prototype.scrollIntoView;
    beforeEach(() => {
      // jsdom has no `scrollIntoView`. Stub it to a NO-OP so the assertion below
      // measures the top-up alone: in a real engine the walk would already have
      // moved the pane most of the way, and what is under test is the remainder.
      origScrollIntoView = Element.prototype.scrollIntoView;
      Element.prototype.scrollIntoView = vi.fn();
    });
    afterEach(() => {
      Element.prototype.scrollIntoView = origScrollIntoView;
    });

    const geometry = (list: HTMLDivElement, scrollHeight: number, scrollTop: number): void => {
      Object.defineProperty(list, "scrollHeight", { value: scrollHeight, configurable: true });
      Object.defineProperty(list, "clientHeight", { value: 300, configurable: true });
      Object.defineProperty(list, "scrollTop", {
        value: scrollTop,
        writable: true,
        configurable: true,
      });
    };

    it("tops the pane up to scrollHeight - clientHeight, not to the tail row's edge", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await waitFor(() => expect(screen.getAllByTestId("scrollback-line")).toHaveLength(3));
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      // A pane parked above the tail, with a real extent. 1000 - 300 = 700.
      geometry(list, 1000, 120);

      // The operator tail — the same `scrollToBottomGesture` the floating button
      // invokes, and the shortest path to the shared write.
      requestScrollToBottom();
      await Promise.resolve();

      expect(list.scrollTop).toBe(700);
    });

    it("never scrolls UP: a stale, too-small maximum leaves the native walk's position alone", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await waitFor(() => expect(screen.getAllByTestId("scrollback-line")).toHaveLength(3));
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      // The UX-8(a3) shape: `scrollHeight` reads SMALLER than where the pane
      // actually is, because the bookkeeping is mid-update. max = 700 < 900.
      // Writing that maximum would drag the reader 200px back UP and undo the
      // very walk the first step performed — and, since the pane leaves the tail
      // only when scrollTop DECREASES (#168), it would also drop followMode.
      geometry(list, 1000, 900);

      requestScrollToBottom();
      await Promise.resolve();

      expect(list.scrollTop).toBe(900);
    });
  });

  // #608 STEP 6 (RED-GREEN behaviour change) — the tail-follow write waits for a
  // MEASURED settle (isSettled: the new tail row has a laid-out box AND the pane
  // sits below its true tail — issue 2382) before scrolling, instead
  // of a fixed rAF×2 — which is not a layout flush on iOS WebKit and scrolled to
  // the STALE pre-layout tail (the #608 §5 off-by-one). The pure isSettled core
  // is unit-tested in scrollAuthority.test.ts; this pins the WIRING: no scroll on
  // stale geometry, then a scroll the frame the row lays out. e2e wiring =
  // chromium bug7-ios-own-msg-visible (STRENGTHENED); real-iOS = device verify.
  describe("#608 — tail-follow waits for measured settle before scrolling (STEP 6)", () => {
    let origScrollIntoView: typeof Element.prototype.scrollIntoView;
    let scrollIntoViewSpy: ReturnType<typeof vi.fn>;
    beforeEach(() => {
      // The module-level readCursorStore is NOT reset by the global beforeEach,
      // so a prior test's seeded cursor leaks in; on a clean-cursor pane it would
      // render an unread marker and the echo append below would fire a
      // marker-activation scroll (block:"start"), polluting the "no scroll on
      // stale geometry" assertion. Reset it here (mirrors the #219-general block's
      // own resetOverlayLock) so this test owns a no-cursor baseline.
      setReadCursorStore({});
      // Same class: the far-behind map is a module singleton too, and the #1229
      // case above leaves `#grappa` far behind — which suppresses the divider
      // the issue 2382 case below needs on screen.
      setFarBehind({});
      origScrollIntoView = Element.prototype.scrollIntoView;
      scrollIntoViewSpy = vi.fn();
      // biome-ignore lint/suspicious/noExplicitAny: jsdom Element type compat
      (Element.prototype as any).scrollIntoView = scrollIntoViewSpy;
    });
    afterEach(() => {
      Element.prototype.scrollIntoView = origScrollIntoView;
    });
    const oneFrame = async (): Promise<void> => {
      await new Promise((r) => requestAnimationFrame(() => r(undefined)));
    };
    const flushFrames = async (n: number): Promise<void> => {
      for (let i = 0; i < n; i += 1) await oneFrame();
    };
    const setBox = (el: Element | null, px: number): void => {
      if (el) Object.defineProperty(el, "offsetHeight", { value: px, configurable: true });
    };

    it("does not tail-follow on stale pre-layout geometry; scrolls once the row has a box below the tail", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;

      // Baseline: the pane sits at its true tail with a laid-out tail row.
      let height = 1000;
      Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
      Object.defineProperty(list, "scrollHeight", { get: () => height, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 500, writable: true, configurable: true });
      setBox(list.lastElementChild, 18);
      await flushFrames(3);
      scrollIntoViewSpy.mockClear();

      // Echo appends (rows 3 → 4). Simulate iOS: the new row is COMMITTED but not
      // laid out — scrollHeight is STALE (still 1000) and the new tail's box is 0.
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      setScrollback({
        "freenode #grappa": [
          ...fixture,
          { ...proto, id: 4, server_time: 1_700_000_003_000, sender: "vjt", body: "echo" },
        ],
      });
      await flushFrames(3);

      // NOT settled (zero box) → no scroll.
      // RED pre-STEP-6: the fixed rAF×2 scrolled here regardless of layout.
      expect(scrollIntoViewSpy).not.toHaveBeenCalled();

      // The box lands but the extent is still stale: the pane still reads as at
      // its tail, so there is nothing below the fold to follow yet.
      setBox(list.lastElementChild, 18);
      await flushFrames(3);
      expect(scrollIntoViewSpy).not.toHaveBeenCalled();

      // Layout lands: the extent grows, the row sits below the tail → one scroll.
      height = 1018;
      await flushFrames(3);

      expect(scrollIntoViewSpy).toHaveBeenCalledWith({ block: "end" });
      expect(list.scrollTop).toBe(height - 500);
    });

    // issue 2382 — the send's two halves arrive on two connections, in either
    // order. When the POST resolves FIRST, the divider collapses (the list
    // shrinks by its height) and the echo lands after it, growing the list by
    // a row no taller than the divider was. Settling on "the extent grew since
    // the last tail write" compared the echo against an extent that still held
    // the divider, saw no growth, and left the write to the fail-safe — which
    // skipped it, because a row is shorter than the 50px at-tail slack. The
    // sent row stayed entirely under the compose.
    it("follows the echo when the POST resolves first and the divider collapses before it lands (issue 2382)", async () => {
      setUserNick("vjt");
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      expect(screen.queryByTestId("unread-marker")).not.toBeNull();
      await flushFrames(3);
      // The operator has touched the pane: the activation latch is handed back,
      // so live appends are tail-followed rather than re-asserted to the divider.
      list.dispatchEvent(new Event("pointerdown", { bubbles: true }));

      const CLIENT = 500;
      const DIVIDER = 24;
      const ROW = 22;
      let height = 1000;
      Object.defineProperty(list, "clientHeight", { value: CLIENT, configurable: true });
      Object.defineProperty(list, "scrollHeight", { get: () => height, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 0, writable: true, configurable: true });

      // A peer line arrives and is tail-followed with the divider still on
      // screen: the last tail write happened at an extent that includes it.
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      const peer = { ...proto, id: 4, server_time: 1_700_000_003_000, sender: "alice", body: "hi" };
      setScrollback({ "freenode #grappa": [...fixture, peer] });
      setBox(list.lastElementChild, ROW);
      await flushFrames(3);
      expect(list.scrollTop).toBe(height - CLIENT);
      expect(screen.queryByTestId("unread-marker")).not.toBeNull();

      // Enter. The POST resolves before the echo: the cursor advances past every
      // loaded row and the divider collapses. The pane stays at its (new) tail.
      scrollIntoViewSpy.mockClear();
      pushOwnSendSubmitted("freenode #grappa");
      seedReadCursor("freenode", "#grappa", 5);
      pushOwnSend("freenode #grappa");
      await waitFor(() => {
        expect(screen.queryByTestId("unread-marker")).toBeNull();
      });
      height -= DIVIDER;
      list.scrollTop = height - CLIENT;
      await flushFrames(2);

      // The echo lands, inside the collapse's settle window, one row tall.
      const echo = { ...proto, id: 5, server_time: 1_700_000_004_000, sender: "vjt", body: "mine" };
      setScrollback({ "freenode #grappa": [...fixture, peer, echo] });
      height += ROW;
      setBox(list.lastElementChild, ROW);
      await flushFrames(35);

      // The sent row is fully above the bottom edge: the pane is at its true tail.
      expect(list.scrollHeight - list.scrollTop - list.clientHeight).toBe(0);
      // …reached by ONE tail write (#625): the collapse's poll found the pane at
      // its tail and wrote nothing, before the echo or at its fail-safe.
      expect(scrollIntoViewSpy.mock.calls.filter(([arg]) => arg?.block === "end")).toHaveLength(1);
    });
  });

  // #310 — the scroll-to-bottom GESTURE (floating button + #243 re-tap)
  // must advance the server read cursor to the NEWEST rendered message.
  // Pre-#310 both funnelled through the pure `scrollToBottom()` helper,
  // which never POSTed a cursor advance — so reaching the bottom did not
  // persist "read to newest", and a later marker re-assert snapped the
  // view back to the divider (~2s later; vjt prod report on #libera). The
  // gesture now runs the same "reached bottom → advance to newest" logic a
  // manual scroll does, capturing the tail id AFTER the (instant) scroll
  // via the shared forward-only `setCursorIfAdvances` path.
  //
  // jsdom is blind to scroll geometry — the button only renders when
  // `!atBottom()`, which never happens under jsdom's zero-geometry — so this
  // drives the SHARED gesture through the #243 re-tap command
  // (`requestScrollToBottom`), the same `scrollToBottomGesture` the button's
  // onClick invokes. The real button DOM tap + the no-snap-back proof live
  // in the issue310 Playwright spec (jsdom can't reproduce the scroll).
  describe("#310 — scroll-to-bottom gesture advances the read cursor", () => {
    it("advances the read cursor to the newest rendered message id on a jump-to-bottom gesture", async () => {
      // Unread present: cursor mid-list at id 1 → ids 2 and 3 are unread.
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // Pane mounted (the deferred re-tap effect is registered) and rows rendered.
      await waitFor(() => {
        expect(screen.getAllByTestId("scrollback-line")).toHaveLength(3);
      });

      // A bare mount/activation is a PROGRAMMATIC scroll — it must NOT advance
      // the cursor (that's the BUGHUNT-2 input-gate contract). Read here and
      // now: post-#887 the read-at-the-tail arm WILL advance it half a second
      // later on this jsdom pane (zero geometry reads as at-the-tail), which
      // is correct and unrelated — the claim being pinned is that the gesture
      // below is what does it, not the mount.
      expect(mockSetCursorIfAdvances).not.toHaveBeenCalled();

      // THE GESTURE: the jump-to-bottom command the floating button + the #243
      // re-tap share.
      requestScrollToBottom();

      // Reaching the bottom advances the cursor to the NEWEST rendered id (3),
      // read AFTER the scroll via lastFullyVisibleRowId's at-bottom short-circuit
      // (the true tail, never a stale pre-scroll id → no #233 clamp no-op).
      await waitFor(() => {
        expect(mockSetCursorIfAdvances).toHaveBeenCalledWith("freenode", "#grappa", 3);
      });
    });
  });

  // C7.6: Clickable nicks in scrollback.
  describe("clickable nicks (C7.6)", () => {
    it("clicking the sender span on a PRIVMSG line opens query window + focuses it", async () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const sender = document.querySelector(".scrollback-sender");
      expect(sender).not.toBeNull();
      sender?.dispatchEvent(new MouseEvent("click", { bubbles: true }));
      expect(mockOpenQueryWindowState).toHaveBeenCalledWith(42, "alice", expect.any(String));
      expect(mockSetSelectedChannel).toHaveBeenCalledWith({
        networkSlug: "freenode",
        channelName: "alice",
        kind: "query",
      });
    });

    // issue 2368 — the rename row the server writes into the OLD nick's query
    // window names where the peer went; the NEW nick is the way to follow.
    it("clicking the new nick on a nick_change line in a query opens the new query", async () => {
      setScrollback({
        "freenode alice": [
          {
            id: 1,
            network: "freenode",
            channel: "alice",
            server_time: 1_700_000_000_000,
            kind: "nick_change",
            sender: "alice",
            body: null,
            meta: { new_nick: "bea" },
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="alice" kind="query" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("alice is now known as bea");
      const nicks = line.querySelectorAll(".scrollback-sender");
      expect(nicks).toHaveLength(2);
      nicks[1]?.dispatchEvent(new MouseEvent("click", { bubbles: true }));
      expect(mockOpenQueryWindowState).toHaveBeenCalledWith(42, "bea", expect.any(String));
      expect(mockSetSelectedChannel).toHaveBeenCalledWith({
        networkSlug: "freenode",
        channelName: "bea",
        kind: "query",
      });
    });

    it("right-clicking the sender span renders the context-menu", async () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const sender = document.querySelector(".scrollback-sender");
      expect(sender).not.toBeNull();
      sender?.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true }));
      await waitFor(() => {
        expect(document.querySelector('[role="menu"]')).not.toBeNull();
      });
    });

    // issue 2430 — the pane hands the menu OUR nick, so "Encrypted query" is
    // disabled on our own line and only there.
    it.each([
      ["vjt", true],
      ["alice", false],
    ])(
      "right-clicking %s's line: Encrypted query disabled = %s (we are vjt)",
      async (sender, disabled) => {
        setUserNick("vjt");
        setScrollback({
          "freenode #grappa": [
            {
              id: 1,
              network: "freenode",
              channel: "#grappa",
              server_time: 1_700_000_000_000,
              kind: "privmsg",
              sender,
              body: "hello",
              meta: {},
            },
          ],
        });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        document
          .querySelector(".scrollback-sender")
          ?.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true }));
        const item = await screen.findByRole("button", { name: /^encrypted query$/i });
        expect((item as HTMLButtonElement).disabled).toBe(disabled);
      },
    );

    it("sender span has .nick-clickable class on PRIVMSG lines", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const sender = document.querySelector(".scrollback-sender");
      expect(sender?.classList.contains("nick-clickable")).toBe(true);
      // #740 — and the shared inline-button reset it now takes its shape
      // from. The CSS half is pinned in sharedButtonRules.test.ts; a rule
      // nothing wears is the #734 failure mode inverted.
      expect(sender?.classList.contains("scrollback-inline-button")).toBe(true);
    });
  });

  // C7.3: unread marker rendering.
  describe("unread marker (C7.3)", () => {
    // readCursor is signal-backed (mock mirrors prod). Each test gets a clean slate.
    beforeEach(() => {
      localStorage.clear();
      setReadCursorStore({});
    });

    afterEach(() => {
      localStorage.clear();
      setReadCursorStore({});
    });

    // #693 — a pane that gave up on contiguity and anchored at the tail.
    // The cursor is still set (and still server-authoritative), but it points
    // BELOW every loaded row, so the divider must stand down and the
    // boundary row must carry the true count instead.
    describe("far-behind boundary row (#693)", () => {
      afterEach(() => {
        setFarBehind({});
        jumpToUnreadSpy.mockClear();
        dismissFarBehindSpy.mockClear();
      });

      it("renders the jump affordance with the server's missed count", () => {
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        expect(screen.getByTestId("far-behind-jump")).toHaveTextContent("3000 unread");
      });

      it("suppresses the in-pane divider, whose count would describe the loaded rows", () => {
        // Without the suppression this pane shows "2 unread" — the loaded
        // rows past the cursor — while 3000 are actually missing.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        expect(screen.queryByTestId("unread-marker")).toBeNull();
      });

      it("keeps the divider and shows no affordance for an ordinary pane", () => {
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        expect(screen.queryByTestId("far-behind-jump")).toBeNull();
        expect(screen.getByTestId("unread-marker")).toHaveTextContent("2 unread");
      });

      it("does not leak another window's far-behind state into this pane", () => {
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #other": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        expect(screen.queryByTestId("far-behind-jump")).toBeNull();
        expect(screen.getByTestId("unread-marker")).toBeInTheDocument();
      });

      it("tapping it asks for the anchor region of THIS window", () => {
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        screen.getByTestId("far-behind-jump").click();
        expect(jumpToUnreadSpy).toHaveBeenCalledWith("freenode", "#grappa");
      });

      // #1765 — the far-behind window can be the ONLY one with unread, and
      // then the `»N` cycle resolves back to it. #1178's scroll-to-bottom exit
      // is dead there (the cursor is frozen), so the verb asks the pane for
      // the bar's jump instead. Asserted through the REAL nonce so both ends
      // of the bridge are pinned; the pane must answer with the SAME gesture
      // the button fires, latch included, not a second copy of it.
      it("runs that same gesture when the »N verb asks for it (#1765)", async () => {
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        // `defer` — the nonce value standing at mount is not a request.
        expect(jumpToUnreadSpy).not.toHaveBeenCalled();

        requestJumpToUnread();
        await Promise.resolve();

        expect(jumpToUnreadSpy).toHaveBeenCalledWith("freenode", "#grappa");
      });

      it("offers the dismiss exit — the only way past the frozen cursor", () => {
        // Without this the operator chats at the tail under a permanent
        // "3000 unread": far-behind freezes the read cursor, so no amount of
        // reading clears it.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        screen.getByTestId("far-behind-dismiss").click();
        expect(dismissFarBehindSpy).toHaveBeenCalledWith("freenode", "#grappa");
      });

      it("dismissing does not leave a top-slammed divider behind", async () => {
        // The frozen `markerCursorId` snapshot is thousands of rows old. Un-
        // suppressing the marker without re-latching would draw "2 unread"
        // across the top of the buffer the instant the operator dismisses —
        // the wrong number the suppression existed to prevent.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        screen.getByTestId("far-behind-dismiss").click();
        // The verb clears the flag server-side; mirror that here.
        setFarBehind({});
        await Promise.resolve();
        expect(screen.queryByTestId("unread-marker")).toBeNull();
      });

      it("renders the bar OUTSIDE the scroll list so a tail-anchored pane shows it", () => {
        // The pane opens at the BOTTOM (no divider to scroll to), so a row
        // in the scroll flow would sit viewports above the fold — the one
        // signal that a region was abandoned, where nobody looks.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const bar = screen.getByTestId("far-behind-bar");
        expect(screen.getByTestId("scrollback").contains(bar)).toBe(false);
      });
    });

    // #1062 — the #280 float stack belongs to the scroll pair. On mobile it is
    // navigated by tapping ONE zone: scroll-to-bottom while there is tail
    // below, then next-active the instant it unmounts. #997 mounted the
    // far-behind ✓ there and put a third meaning under that thumb, on exactly
    // the windows the round trip is for; the gesture went back to the bar,
    // where it has a label, and #1019 makes the reach argument moot anyway
    // (leaving the window already dismisses).
    describe("the far-behind state adds nothing to the float stack (#1062)", () => {
      afterEach(() => {
        setFarBehind({});
        jumpToUnreadSpy.mockClear();
        dismissFarBehindSpy.mockClear();
      });

      const stackChildCount = (container: HTMLElement): number =>
        container.querySelector(".scrollback-float-stack")?.childElementCount ?? -1;

      it("leaves the stack exactly as an ordinary pane renders it", () => {
        // Compared against an ORDINARY pane rather than pinned to a literal
        // count: a legitimately new PERMANENT control appears in both and must
        // not read as this regression, while anything the far-behind flag
        // mounts shows up as a difference.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        const ordinary = render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const baseline = stackChildCount(ordinary.container);
        // -1 means the stack itself is gone; the comparison below would then
        // pass by measuring nothing.
        expect(baseline).toBeGreaterThanOrEqual(0);
        ordinary.unmount();

        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        const farBehind = render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        // The precondition: this pane really is in the far-behind arm.
        expect(screen.getByTestId("far-behind-bar")).toBeInTheDocument();
        expect(stackChildCount(farBehind.container)).toBe(baseline);
      });

      it("keeps the one dismiss inside the bar, next to the count it clears", () => {
        // A bare corner glyph cannot say "you are N behind"; the bar can, and
        // the gesture belongs beside the state it acts on.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const dismisses = screen.getAllByTestId(/far-behind.*dismiss/);
        expect(dismisses).toHaveLength(1);
        expect(screen.getByTestId("far-behind-bar").contains(dismisses[0] ?? null)).toBe(true);
      });
    });

    // #1019 — the third exit, and it costs no click. The bar's two exits are
    // both deliberate gestures, and #693 froze the cursor precisely so that
    // nothing passive could take them. But WALKING AWAY from a window is not
    // passive: it is the same "I'm done with those" sentence the × speaks, so
    // it gets the same effect. The freeze itself is untouched — the leave
    // writer is ROUTED to the dismiss, not released through
    // `setCursorIfAdvances`, which must keep holding back the other three.
    describe("leaving a far-behind window dismisses it (#1019)", () => {
      afterEach(() => {
        setFarBehind({});
        jumpToUnreadSpy.mockClear();
        dismissFarBehindSpy.mockClear();
      });

      // A real selection change, driven the way the #608 switch specs drive
      // one: a signal on `channelName`, so the pane's `on(key, prevKey)` leave
      // arm fires against a genuinely-changed key. Directly calling
      // `dismissFarBehind` would assert nothing about who calls it.
      const switchAwayFrom = async (farBehindOn: string | null) => {
        const [chan, setChan] = createSignal("#a");
        setScrollback({ "freenode #a": fixture, "freenode #b": fixture });
        if (farBehindOn !== null) {
          setFarBehind({ [farBehindOn]: { missed: 3000, resumeFrom: 1 } });
        }
        render(() => <ScrollbackPane networkSlug="freenode" channelName={chan()} kind="channel" />);
        // jsdom leaves scrollTo undefined; the key-change smooth-scroll
        // interrupt calls it on the switch (same stub as the #608 specs).
        (screen.getByTestId("scrollback") as HTMLDivElement).scrollTo = vi.fn();
        dismissFarBehindSpy.mockClear();
        mockSetCursorIfAdvances.mockClear();
        setChan("#b");
        // Synchronous flush only: the #887 read-at-the-tail arm lands its own
        // write 500 ms later, and this assertion is about the leave.
        await Promise.resolve();
      };

      it("marks the LEAVING window read, the same verb the × fires", async () => {
        await switchAwayFrom("freenode #a");
        expect(dismissFarBehindSpy).toHaveBeenCalledWith("freenode", "#a");
      });

      it("does not offer the abandoned tail to the frozen forward-only door", async () => {
        // The whole point of routing rather than relaxing: if the leave still
        // walks through `setCursorIfAdvances`, then either the freeze drops it
        // (nothing happens, the defect stands) or the freeze was loosened for
        // everybody — the #693 regression this issue must not cause.
        await switchAwayFrom("freenode #a");
        expect(mockSetCursorIfAdvances).not.toHaveBeenCalledWith(
          "freenode",
          "#a",
          expect.anything(),
        );
      });

      it("leaves an ordinary window on its existing settle path", async () => {
        await switchAwayFrom(null);
        expect(mockSetCursorIfAdvances).toHaveBeenCalledWith("freenode", "#a", 3);
        expect(dismissFarBehindSpy).not.toHaveBeenCalled();
      });

      it("does not dismiss a window it is switching TO", async () => {
        // The arm reads `prevKey`. Keying it off the pane's live props would
        // burn the ARRIVING window's abandoned region on every switch into it.
        await switchAwayFrom("freenode #b");
        expect(dismissFarBehindSpy).not.toHaveBeenCalled();
      });

      it("keeps the visibility-hide writer frozen — backgrounding is not leaving", async () => {
        // Q1 ruled by vjt: only a window switch inside cic dismisses. A phone
        // lock is not a statement about one window, and routing it here would
        // burn the region on every screen blank.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        dismissFarBehindSpy.mockClear();
        setDocVisible(false);
        await new Promise((r) => setTimeout(r, 0));
        expect(dismissFarBehindSpy).not.toHaveBeenCalled();
      });

      it("keeps the scroll-settle writer frozen — reading at the tail is not leaving", async () => {
        // The other back door onto the same cursor. Reading the newest rows of
        // a far-behind window says nothing about the thousands below them.
        const rows: ScrollbackMessage[] = Array.from({ length: 30 }, (_, i) => ({
          id: i + 1,
          network: "freenode",
          channel: "#grappa",
          server_time: i + 1,
          kind: "privmsg",
          sender: "alice",
          body: `row ${i + 1}`,
          meta: {},
        }));
        setScrollback({ "freenode #grappa": rows });
        setFarBehind({ "freenode #grappa": { missed: 3000, resumeFrom: 1 } });
        const { container } = render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement;
        // A real input event arms the settle gate (BUGHUNT-2), so the timer
        // genuinely fires — otherwise this would pass on the gate, not the freeze.
        list.dispatchEvent(new Event("pointerdown", { bubbles: true }));
        dismissFarBehindSpy.mockClear();
        list.scrollTop = 100;
        list.dispatchEvent(new Event("scroll"));
        await new Promise((r) => setTimeout(r, 700));
        expect(dismissFarBehindSpy).not.toHaveBeenCalled();
      });
    });

    // issue 2613 — the pane unmounts for any window whose kind
    // `kindHasScrollback` rejects: Shell draws that window in its own Match, so
    // a switch to it unmounts the pane instead of changing its key. The leave
    // is then written from `onCleanup`, and there the reactive props already
    // name the window being OPENED. Shell's Switch is reproduced here because that is
    // what makes the props move before the dispose: the selection is one
    // signal read by both the Match and the pane's props.
    describe("a switch that unmounts the pane marks the window it LEAVES read (issue 2613)", () => {
      // `#b` carries its own ids, so a write naming one channel with the
      // other's row is told apart from the right one.
      const fixtureB = fixture.map((m) => ({ ...m, id: m.id + 10, channel: "#b" }));

      // Opens `shown[0]`, walks the pane through the rest of `shown` (switches
      // that keep it mounted), then leaves for `arriving`, which unmounts it.
      // Only the writes of that last switch are kept.
      const leaveFor = async (shown: string[], arriving: string) => {
        const [sel, setSel] = createSignal({ name: shown[0] ?? "", sharesPane: true });
        setScrollback({ "freenode #a": fixture, "freenode #b": fixtureB });
        render(() => (
          <Switch>
            <Match when={sel().sharesPane}>
              <ScrollbackPane networkSlug="freenode" channelName={sel().name} kind="channel" />
            </Match>
            <Match when={!sel().sharesPane}>
              <div data-testid="other-pane" />
            </Match>
          </Switch>
        ));
        // jsdom leaves scrollTo undefined; the key-change smooth-scroll
        // interrupt calls it on every switch that keeps the pane.
        (screen.getByTestId("scrollback") as HTMLDivElement).scrollTo = vi.fn();
        for (const name of shown.slice(1)) {
          setSel({ name, sharesPane: true });
          await Promise.resolve();
        }
        mockSetCursorIfAdvances.mockClear();
        setSel({ name: arriving, sharesPane: false });
        await Promise.resolve();
      };

      it("leaving a channel for an encrypted query writes the channel's cursor", async () => {
        // Before the cure the one write named `$e2e:bob`, which `setReadCursor`
        // drops as a virtual window: the channel kept the cursor of its last
        // settle, and coming back latched the divider there.
        await leaveFor(["#a"], "$e2e:bob");
        expect(mockSetCursorIfAdvances.mock.calls).toEqual([["freenode", "#a", 3]]);
      });

      it("leaving a channel for $home writes the channel's cursor", async () => {
        await leaveFor(["#a"], "$home");
        expect(mockSetCursorIfAdvances.mock.calls).toEqual([["freenode", "#a", 3]]);
      });

      it("after a switch that kept the pane, the leave names the window switched TO", async () => {
        // The pane remembers the window it shows; a channel-to-channel switch
        // must move that memory, or every later settle writes the new
        // window's rows under the first one's name.
        await leaveFor(["#a", "#b"], "$home");
        expect(mockSetCursorIfAdvances.mock.calls).toEqual([["freenode", "#b", 13]]);
      });
    });

    // #947 — the notch after #693. The operator took the jump, so the flag is
    // gone and the divider is back; but the jump could only carry ONE page of
    // the gap, so counting the loaded rows reports the page size. The number
    // they tapped ("3000 unread — jump back") and the number they land on must
    // be the same number.
    describe("truncated unread region (#947)", () => {
      afterEach(() => setMeasuredUnread({}));

      it("labels the divider with the server's count, not the loaded rows", () => {
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setMeasuredUnread({ "freenode #grappa": { at: 1, count: 3000, through: 3 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        expect(screen.getByTestId("unread-marker")).toHaveTextContent("3000 unread messages");
      });

      it("still PLACES the divider by the loaded rows", () => {
        // Only the label is carried. Placement stays loaded-row math — the
        // divider has to sit between the last read row and the first unread
        // row that is actually in the pane, and no server count can say where
        // that is.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setMeasuredUnread({ "freenode #grappa": { at: 1, count: 3000, through: 3 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const flow = Array.from(
          screen
            .getByTestId("scrollback")
            .querySelectorAll('[data-testid="unread-marker"], .scrollback-line[data-msg-id]'),
        );
        const markerAt = flow.findIndex((n) => n.getAttribute("data-testid") === "unread-marker");
        expect(markerAt).toBeGreaterThan(0); // read context above it
        expect(flow[markerAt - 1]?.getAttribute("data-msg-id")).toBe(String(fixture[0]?.id));
        expect(flow[markerAt + 1]?.getAttribute("data-msg-id")).toBe(String(fixture[1]?.id));
      });

      it("ignores a measurement anchored ABOVE this cursor", () => {
        // The count answers "how many rows follow id 999", which says nothing
        // about a divider frozen at 1 — the region it describes starts above
        // the reader. Spending it would UNDER-report by everything in between.
        //
        // issue 2069 narrowed this arm. It used to read "a DIFFERENT cursor",
        // and the opposite case — a cursor that has advanced INTO the measured
        // region — is no longer discarded but subtracted, which is the whole
        // of symptom B: discarding it dropped the badge to the fetch page and
        // then to zero. Only the anchored-above direction is unspendable, and
        // it is unspendable because the client has no way to reach it.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setMeasuredUnread({ "freenode #grappa": { at: 999, count: 3000, through: 1200 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        expect(screen.getByTestId("unread-marker")).toHaveTextContent("2 unread messages");
      });

      it("stands the measurement down once the cursor leaves the accountable run", () => {
        // issue 2069 — `through` is the top of the contiguous run the jump
        // loaded (and `loadNewer` extends). Past it the pane cannot say how
        // much of the measured region the cursor consumed, so the record must
        // stop answering rather than subtract only what it happens to hold:
        // an own send lands the cursor at the tip with nothing unread, and a
        // measurement that kept spending would report thousands.
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setMeasuredUnread({ "freenode #grappa": { at: 0, count: 3000, through: 0 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        expect(screen.getByTestId("unread-marker")).toHaveTextContent("2 unread messages");
      });

      it("does not leak another window's measurement into this pane", () => {
        seedReadCursor("freenode", "#grappa", 1);
        setScrollback({ "freenode #grappa": fixture });
        setMeasuredUnread({ "freenode #other": { at: 1, count: 3000, through: 3 } });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        expect(screen.getByTestId("unread-marker")).toHaveTextContent("2 unread messages");
      });
    });

    it("renders no unread-marker when no read cursor is set for the window", () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.queryByTestId("unread-marker")).toBeNull();
    });

    it("renders no unread-marker when cursor equals last message id (all read)", () => {
      // cursor at or after all messages → nothing unread
      seedReadCursor("freenode", "#grappa", fixture[fixture.length - 1]?.id ?? 0);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.queryByTestId("unread-marker")).toBeNull();
    });

    it("renders an unread-marker between read and unread messages when cursor is set mid-list", () => {
      // cursor sits at msg id=1 → msg id=2 and id=3 are unread (id > cursor)
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const marker = screen.getByTestId("unread-marker");
      expect(marker).toBeInTheDocument();
      // Label must state the unread count (2 unread: msg 2 and msg 3)
      expect(marker).toHaveTextContent("2 unread");
    });

    it("unread-marker appears BEFORE the first unread message in DOM order", () => {
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const marker = screen.getByTestId("unread-marker");
      const lines = screen.getAllByTestId("scrollback-line");
      // lines[0] = msg id=1 (read), then marker, then lines[1]=msg id=2, lines[2]=msg id=3
      // DOM: marker must come after lines[0] but before lines[1]
      const markerPos = marker.compareDocumentPosition(lines[1] as Node);
      // DOCUMENT_POSITION_FOLLOWING (4) means lines[1] follows marker
      expect(markerPos & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
      const readPos = lines[0]?.compareDocumentPosition(marker);
      // lines[0] should precede marker
      expect(readPos !== undefined && readPos & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    });

    it("renders unread count of 1 when only the last message is unread", () => {
      // cursor sits at msg id=2 → only msg id=3 is unread
      seedReadCursor("freenode", "#grappa", 2);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const marker = screen.getByTestId("unread-marker");
      expect(marker).toHaveTextContent("1 unread");
    });

    it("renders unread count of 3 when cursor is before all messages (all unread)", () => {
      // cursor at 0 → all 3 messages are unread
      seedReadCursor("freenode", "#grappa", 0);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const marker = screen.getByTestId("unread-marker");
      expect(marker).toHaveTextContent("3 unread");
    });

    // Operator-action echoes (numeric-derived NOTICE rows like a 401
    // ERR_NOSUCHNICK reply to /msg) must NOT be counted in the unread
    // marker — they're feedback to the operator's own action, mirroring
    // the subscribe.ts sidebar-badge gate. Without this exclusion, every
    // /msg-to-ghost roundtrip pins a phantom "1 unread message" marker
    // above the 401 reply in the operator's own query window.
    it("does NOT count numeric-derived notice rows toward the unread marker", () => {
      const ghostFixture: ScrollbackMessage[] = [
        {
          id: 10,
          network: "freenode",
          channel: "ghost",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "hi",
          meta: {},
        },
        {
          // 401 ERR_NOSUCHNICK reply — server-routed numeric, persisted
          // via Session.Server.handle_numeric_with_routing.
          id: 11,
          network: "freenode",
          channel: "ghost",
          server_time: 1_700_000_001_000,
          kind: "notice",
          sender: "raccooncity.azzurra.chat",
          body: "No such nick/channel",
          meta: { numeric: 401, severity: "error" },
        },
      ];
      // cursor sits at the operator's own PRIVMSG id → only the 401
      // notice has id > cursor. Without the predicate the marker would
      // render "1 unread"; with it, no marker at all.
      seedReadCursor("freenode", "ghost", 10);
      setScrollback({ "freenode ghost": ghostFixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="ghost" kind="query" />);
      expect(screen.queryByTestId("unread-marker")).toBeNull();
    });

    // Symmetry check: a peer-originated NOTICE (no meta.numeric) IS a
    // real unsolicited message and MUST still produce the marker.
    it("DOES count peer notice rows (no meta.numeric) toward the unread marker", () => {
      const peerNoticeFixture: ScrollbackMessage[] = [
        {
          id: 20,
          network: "freenode",
          channel: "NickServ",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "identify pw",
          meta: {},
        },
        {
          id: 21,
          network: "freenode",
          channel: "NickServ",
          server_time: 1_700_000_001_000,
          kind: "notice",
          sender: "NickServ",
          body: "You are now identified",
          meta: {},
        },
      ];
      seedReadCursor("freenode", "NickServ", 20);
      setScrollback({ "freenode NickServ": peerNoticeFixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="NickServ" kind="query" />);
      const marker = screen.getByTestId("unread-marker");
      expect(marker).toHaveTextContent("1 unread");
    });

    // FREEZE CONTRACT (2026-06-08, vjt "step-away" request): the unread
    // marker is FROZEN for the lifetime of a focus session. A bare
    // mid-view cursor advance — own scroll-settle echo OR cross-device
    // `read_cursor_set` — does NOT move the divider. The marker re-latches
    // to the live cursor only on a focus acquisition (channel-switch = key
    // change, or tab/app visibility-return). Rationale: the divider must
    // not yank under the operator's eyes while they read; it settles to
    // the new position when they step away and back.
    //
    // This REVISES the original CP29 R-4 "Bug A" contract (which asserted
    // the marker disappears immediately on any live-cursor advance). The
    // signal map stays reactive — sidebar badges + selection.ts unread
    // counts still update live; only ScrollbackPane's in-pane marker reads
    // the frozen `markerCursorId` snapshot instead of the live cursor.
    //
    // cic cannot distinguish own-echo from cross-device at the
    // `applyReadCursorSet` boundary (same wire bytes), so the freeze is
    // uniform: cross-device reads reflect on the next refocus, not
    // mid-stare. Accepted tradeoff (vjt: "consistency").
    it("Bug A (revised): bare cursor advance keeps the marker frozen; so does a visibility-return; an own send releases it", async () => {
      const { applyReadCursorSet } = await import("../lib/readCursor");
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      // 4 unread from peer, cursor at 0 → "4 unread". sessionTopId latches 13.
      const fourUnread: ScrollbackMessage[] = [
        { ...proto, id: 10, server_time: 100, sender: "vjt", body: "msg1" },
        { ...proto, id: 11, server_time: 101, sender: "vjt", body: "msg2" },
        { ...proto, id: 12, server_time: 102, sender: "vjt", body: "msg3" },
        { ...proto, id: 13, server_time: 103, sender: "vjt", body: "msg4" },
      ];
      seedReadCursor("freenode", "#grappa", 0);
      setScrollback({ "freenode #grappa": fourUnread });
      setDocVisible(true);
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // Bare mid-view advance to the latest id. NO focus event.
      applyReadCursorSet("freenode", "#grappa", 13);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      // FROZEN: marker unchanged despite the live cursor reaching sessionTopId.
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // issue 2032 — a tab/app visibility-return is a RESUME, not a focus
      // acquisition, so it does NOT re-latch: the divider still reads its
      // frozen count after a full hide→show cycle.
      //
      // This block used to assert the divider VANISHED here (freeze-contract
      // "option (b)"). That is the behaviour 2032 reversed: re-latching
      // materialises a divider move the reader never asked for, and the
      // `rows()` recompute it triggers recreates the ref-keyed `<For>` list,
      // collapsing their scrollTop to 0.
      setDocVisible(false);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      setDocVisible(true);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // An own send IS an explicit caught-up acquisition and still releases it
      // (the live cursor already reached sessionTopId above).
      pushOwnSend("freenode #grappa");
      await waitFor(() => {
        expect(screen.queryByTestId("unread-marker")).toBeNull();
      });
    });

    it("marker stays frozen at its mount count while the cursor advances mid-view", async () => {
      const { applyReadCursorSet } = await import("../lib/readCursor");
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      const fourUnread: ScrollbackMessage[] = [
        { ...proto, id: 60, server_time: 100, sender: "alice", body: "u1" },
        { ...proto, id: 61, server_time: 101, sender: "alice", body: "u2" },
        { ...proto, id: 62, server_time: 102, sender: "alice", body: "u3" },
        { ...proto, id: 63, server_time: 103, sender: "alice", body: "u4" },
      ];
      // cursor at 59 → marker before id 60, "4 unread". sessionTopId latches 63.
      seedReadCursor("freenode", "#grappa", 59);
      setScrollback({ "freenode #grappa": fourUnread });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // Operator scroll-settle (or cross-device) advances the cursor partway
      // through the unread block. NO focus event → divider must not move.
      applyReadCursorSet("freenode", "#grappa", 62);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");
    });

    // issue 2032 — the INVERSE of what this case used to pin. It was
    // "marker re-latches to the advanced cursor on visibility-return (option
    // b)"; the owner ruling on 2032 made a visibility-return a RESUME, so the
    // frozen divider must survive it untouched. A deliberate switch, a
    // cold-mount and an own send still re-latch — covered by their own cases.
    it("marker does NOT re-latch on visibility-return — a resume is not a focus acquisition", async () => {
      const { applyReadCursorSet } = await import("../lib/readCursor");
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      const fourUnread: ScrollbackMessage[] = [
        { ...proto, id: 60, server_time: 100, sender: "alice", body: "u1" },
        { ...proto, id: 61, server_time: 101, sender: "alice", body: "u2" },
        { ...proto, id: 62, server_time: 102, sender: "alice", body: "u3" },
        { ...proto, id: 63, server_time: 103, sender: "alice", body: "u4" },
      ];
      seedReadCursor("freenode", "#grappa", 59);
      setScrollback({ "freenode #grappa": fourUnread });
      setDocVisible(true);
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // Advance cursor to 62 while frozen — marker holds at 4.
      applyReadCursorSet("freenode", "#grappa", 62);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // Step away + back. Pre-2032 the divider re-latched to the live cursor
      // (62) and collapsed to "1 unread" — moving under a reader who only
      // stepped away. It must now hold at "4 unread": same rows, same frozen
      // boundary, nothing moved.
      setDocVisible(false);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      setDocVisible(true);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");
    });

    // Send-relatch (2026-06-09, vjt prod report): a focused OWN send must
    // collapse the in-pane `── XX unread ──` divider immediately. The
    // freeze contract (cp56) froze the divider against PASSIVE advances
    // (scroll-settle echo, cross-device read_cursor_set) so it doesn't
    // yank while reading — but it also stopped a SEND from clearing it,
    // and vjt reported "a '1 unread' marker that didn't disappear on send
    // a new message". A send is an explicit caught-up action (not a
    // background advance), so it re-latches `markerCursorId` to the now-
    // advanced live cursor, the way a focus acquisition does. Passive
    // advances stay frozen — proven by the three tests above which drive
    // `applyReadCursorSet` (NOT `lastOwnSend`) and still hold their count.
    it("focused own send re-latches the marker → divider collapses immediately", async () => {
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      // 4 unread from a peer, cursor at 9 → marker before id 10, "4 unread".
      // sessionTopId latches 13 at mount.
      const fourUnread: ScrollbackMessage[] = [
        { ...proto, id: 10, server_time: 100, sender: "alice", body: "u1" },
        { ...proto, id: 11, server_time: 101, sender: "alice", body: "u2" },
        { ...proto, id: 12, server_time: 102, sender: "alice", body: "u3" },
        { ...proto, id: 13, server_time: 103, sender: "alice", body: "u4" },
      ];
      setUserNick("vjt");
      seedReadCursor("freenode", "#grappa", 9);
      setScrollback({ "freenode #grappa": fourUnread });
      setDocVisible(true);
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // Operator sends in the focused channel. Production: the own row
      // (id 14) appends via WS and `sendMessage` advances the live cursor
      // optimistically to 14, then fires `lastOwnSend`. Mirror both: the
      // cursor advance (seedReadCursor) AND the own-send signal.
      const ownRow: ScrollbackMessage = {
        ...proto,
        id: 14,
        server_time: 104,
        sender: "vjt",
        body: "my reply",
      };
      setScrollback({ "freenode #grappa": [...fourUnread, ownRow] });
      seedReadCursor("freenode", "#grappa", 14);
      pushOwnSend("freenode #grappa");

      // Divider collapses on the next flush — NO window-switch needed.
      await waitFor(() => {
        expect(screen.queryByTestId("unread-marker")).toBeNull();
      });
    });

    // #580 — the divider re-latch must stay bound to the CONFIRMED cursor
    // (post-POST `lastOwnSend`), NOT the submit-time snap signal. Model the
    // production timing: enter is pressed (submit fires) and the POST later
    // resolves + advances the LIVE cursor, but the frozen divider must not
    // move on the submit signal — else a send would clear the "unread" marker
    // reading a cursor before its own row was confirmed. This guards against
    // re-coupling the two concerns #580 deliberately split.
    it("submit-time signal does NOT re-latch the divider; only lastOwnSend does (#580 split)", async () => {
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      const fourUnread: ScrollbackMessage[] = [
        { ...proto, id: 10, server_time: 100, sender: "alice", body: "u1" },
        { ...proto, id: 11, server_time: 101, sender: "alice", body: "u2" },
        { ...proto, id: 12, server_time: 102, sender: "alice", body: "u3" },
        { ...proto, id: 13, server_time: 103, sender: "alice", body: "u4" },
      ];
      setUserNick("vjt");
      seedReadCursor("freenode", "#grappa", 9);
      setScrollback({ "freenode #grappa": fourUnread });
      setDocVisible(true);
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // The POST resolves and advances the LIVE cursor to the sent row (13).
      // The frozen divider (markerCursorId, latched at mount to 9) must NOT
      // move on the submit-time signal — that signal owns only the network-
      // independent snap. If the re-latch were (wrongly) coupled to submit,
      // the divider would collapse here reading the advanced cursor.
      seedReadCursor("freenode", "#grappa", 13);
      pushOwnSendSubmitted("freenode #grappa");
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // Only the post-resolve `lastOwnSend` re-latches the divider to the
      // confirmed cursor → it collapses.
      pushOwnSend("freenode #grappa");
      await waitFor(() => {
        expect(screen.queryByTestId("unread-marker")).toBeNull();
      });
    });

    // Send-relatch isolation: a send to a DIFFERENT window (e.g. `/msg`
    // to a query) must NOT collapse THIS pane's frozen divider. The
    // re-latch is keyed to the pane's own `(slug, channel)`.
    it("own send to a DIFFERENT window leaves this pane's marker frozen", async () => {
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      const fourUnread: ScrollbackMessage[] = [
        { ...proto, id: 10, server_time: 100, sender: "alice", body: "u1" },
        { ...proto, id: 11, server_time: 101, sender: "alice", body: "u2" },
        { ...proto, id: 12, server_time: 102, sender: "alice", body: "u3" },
        { ...proto, id: 13, server_time: 103, sender: "alice", body: "u4" },
      ];
      setUserNick("vjt");
      seedReadCursor("freenode", "#grappa", 9);
      setScrollback({ "freenode #grappa": fourUnread });
      setDocVisible(true);
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // Send lands on a sibling window's key — wrong (slug, channel).
      pushOwnSend("freenode bob");
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");
    });

    // Send-relatch dedup guard (2026-06-09): a SECOND send to the same
    // channel must also hide the marker. `lastOwnSend` carries the same
    // key string both times; without `equals: false` SolidJS Object.is-
    // dedups the repeat set → the effect never re-runs → the marker
    // sticks. Repro: send in #foo (hides) → switch away → peer messages
    // #foo → switch back, marker re-shows → reply in #foo (same key) →
    // must hide. The switch-away-and-back is modelled by a remount
    // (fresh sessionTopId), which is what a real channel-switch does.
    it("a repeat send to the same channel re-hides a re-shown marker", async () => {
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      setUserNick("vjt");
      const peerRows: ScrollbackMessage[] = [
        { ...proto, id: 10, server_time: 10, sender: "alice", body: "u1" },
        { ...proto, id: 11, server_time: 11, sender: "alice", body: "u2" },
        { ...proto, id: 12, server_time: 12, sender: "alice", body: "u3" },
        { ...proto, id: 13, server_time: 13, sender: "alice", body: "u4" },
      ];
      const ownR1: ScrollbackMessage = {
        ...proto,
        id: 14,
        server_time: 14,
        sender: "vjt",
        body: "r1",
      };

      // First focus: marker showing (cursor 9 < peer ids, sessionTop 13).
      seedReadCursor("freenode", "#grappa", 9);
      setScrollback({ "freenode #grappa": peerRows });
      setDocVisible(true);
      const first = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("4 unread");

      // Send #1 → marker hides (own row 14, cursor → 14).
      setScrollback({ "freenode #grappa": [...peerRows, ownR1] });
      seedReadCursor("freenode", "#grappa", 14);
      pushOwnSend("freenode #grappa");
      await waitFor(() => expect(screen.queryByTestId("unread-marker")).toBeNull());

      // Switch away + back (remount = fresh sessionTopId). A peer messaged
      // #foo while away (id 15) → cursor 14 < new sessionTop 15 → marker
      // re-shows "1 unread".
      first.unmount();
      const peerWhileAway: ScrollbackMessage = {
        ...proto,
        id: 15,
        server_time: 15,
        sender: "alice",
        body: "while away",
      };
      setScrollback({ "freenode #grappa": [...peerRows, ownR1, peerWhileAway] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("1 unread");

      // Reply AGAIN in #foo — SAME channel-key as send #1. Must re-hide.
      const ownR2: ScrollbackMessage = {
        ...proto,
        id: 16,
        server_time: 16,
        sender: "vjt",
        body: "r2",
      };
      setScrollback({ "freenode #grappa": [...peerRows, ownR1, peerWhileAway, ownR2] });
      seedReadCursor("freenode", "#grappa", 16);
      pushOwnSend("freenode #grappa");
      await waitFor(() => expect(screen.queryByTestId("unread-marker")).toBeNull());
    });

    // Bug A repro variant (vjt steps 7–8): subsequent post-mount arrivals
    // must NOT resurrect the marker (sessionTopId boundary excludes them).
    it("Bug A: marker stays absent for live-arrivals after mount-time cursor was current", async () => {
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");
      const initial: ScrollbackMessage[] = [
        { ...proto, id: 20, server_time: 100, sender: "vjt", body: "old" },
      ];
      seedReadCursor("freenode", "#grappa", 20);
      setScrollback({ "freenode #grappa": initial });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // Cursor caught up — no marker. sessionTopId latches to 20.
      expect(screen.queryByTestId("unread-marker")).toBeNull();

      // A new own-msg arrives via WS append. It has id=21 > sessionTopId=20
      // so the marker stays absent regardless of cursor — it's live-read
      // by the focus-session boundary rule (target-window UX rule).
      const ownMsg: ScrollbackMessage = {
        id: 21,
        network: "freenode",
        channel: "#grappa",
        server_time: 200,
        kind: "privmsg",
        sender: "alice",
        body: "fresh",
        meta: {},
      };
      setScrollback({ "freenode #grappa": [...initial, ownMsg] });

      await waitFor(() => {
        // The append's signal write re-runs the rows memo; sessionTopId=20
        // excludes msg 21 from the unread set → no marker.
        expect(screen.queryByTestId("unread-marker")).toBeNull();
      });
    });

    // #168 (2026-07-02): the unread divider is now DISPLAY-ONLY — it carries
    // no ref and is never a scroll anchor. The former REV-G `markerRef`
    // signal + scroll-to-marker branch (the SECOND scrollTop authority that
    // raced the tail-follow and yanked the view up on send) was removed; the
    // pane collapses to ONE always-bottom authority. This pins that a
    // mid-channel divider removal via focus re-acquisition re-activates the
    // pane cleanly and leaves it FOLLOWING the tail: atBottom stays true, so
    // the floating scroll-to-bottom button is not rendered (a regression that
    // reintroduced the marker anchor would set atBottom=false and surface the
    // button). Supersedes the REV-G H23 stale-ref pin — that bug class is now
    // structurally impossible (no ref exists).
    it("#168: divider removal on focus re-acquisition keeps the pane at the tail (display-only marker)", async () => {
      const { applyReadCursorSet } = await import("../lib/readCursor");
      const proto = fixture[0];
      if (!proto) throw new Error("fixture[0] missing");

      const fourUnread: ScrollbackMessage[] = [
        { ...proto, id: 50, server_time: 100, sender: "alice", body: "u1" },
        { ...proto, id: 51, server_time: 101, sender: "alice", body: "u2" },
        { ...proto, id: 52, server_time: 102, sender: "alice", body: "u3" },
        { ...proto, id: 53, server_time: 103, sender: "alice", body: "u4" },
      ];
      seedReadCursor("freenode", "#grappa", 0);
      setScrollback({ "freenode #grappa": fourUnread });
      setDocVisible(true);
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);

      // Divider present after mount (frozen-display contract).
      expect(screen.getByTestId("unread-marker")).toBeInTheDocument();

      // FREEZE CONTRACT (2026-06-08): a bare cursor advance no longer removes
      // the divider — it's frozen. The divider row unmounts when a FOCUS
      // ACQUISITION re-latches the frozen boundary past the unread block.
      // Advance the live cursor, then drive an OWN SEND: that re-latches
      // markerCursorId=53 → divider unmounts.
      //
      // issue 2032 — this used to drive a visibility-return instead. A resume
      // no longer re-latches, so it can no longer remove the divider; the
      // property under test here is the #168 display-only one (removal leaves
      // the pane following the tail), not which trigger does the removing, so
      // the trigger was swapped for one that still qualifies.
      applyReadCursorSet("freenode", "#grappa", 53);
      pushOwnSend("freenode #grappa");
      await waitFor(() => {
        expect(screen.queryByTestId("unread-marker")).toBeNull();
      });

      // A SECOND visibility-return re-activates the pane cleanly: divider
      // stays gone and the pane follows the tail (atBottom ⇒ the floating
      // scroll-to-bottom button is NOT rendered).
      setDocVisible(false);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      setDocVisible(true);
      await new Promise((r) => queueMicrotask(() => r(undefined)));
      expect(screen.queryByTestId("unread-marker")).toBeNull();
      expect(screen.queryByTestId("scroll-to-bottom")).toBeNull();
    });

    // CP29 R-6: vjt's "/part → /join shows 'unread messages' for my own
    // join action" bug. Pre-fix the unreadCount filter only excluded
    // `isOperatorActionEcho` (numeric NOTICEs); own JOIN/PART/etc rows
    // landing in `(cursor, sessionTopId]` produced a phantom marker.
    // The new shared `isOwnPresenceEvent` predicate (lib/ownPresenceEvent)
    // is mirrored from subscribe.ts's sidebar badge gate so the in-pane
    // marker derivation and the badge-bump suppression stay aligned.
    it("does NOT count own JOIN row toward the unread marker (vjt /part-/join bug)", () => {
      setUserNick("vjt");
      const ownRejoinFixture: ScrollbackMessage[] = [
        {
          id: 30,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "earlier",
          meta: {},
        },
        // Operator's own JOIN after a /part → /join cycle. Pre-R-6 this
        // bumped the in-pane marker to "1 unread"; post-R-6 the predicate
        // gates it out and no marker renders.
        {
          id: 31,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_001_000,
          kind: "join",
          sender: "vjt",
          body: null,
          meta: {},
        },
      ];
      seedReadCursor("freenode", "#grappa", 30);
      setScrollback({ "freenode #grappa": ownRejoinFixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.queryByTestId("unread-marker")).toBeNull();
    });

    it("does NOT count own PART row toward the unread marker", () => {
      setUserNick("vjt");
      const ownPartFixture: ScrollbackMessage[] = [
        {
          id: 40,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "earlier",
          meta: {},
        },
        {
          id: 41,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_001_000,
          kind: "part",
          sender: "vjt",
          body: "leaving",
          meta: {},
        },
      ];
      seedReadCursor("freenode", "#grappa", 40);
      setScrollback({ "freenode #grappa": ownPartFixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.queryByTestId("unread-marker")).toBeNull();
    });

    // 🔴 issue 2069 — this arm used to be "DOES count peer JOIN row toward the
    // unread marker" and asserted `"1 unread"`, i.e. this pane rendering
    // "1 unread message" for a JOIN. It was asserting the defect: over the
    // same fixture the sidebar pill reported nothing at all, because the pill
    // splits on `isContentKind` and this line did not. Measured on
    // `b7989f4ba`, 150 rows past the cursor: pill 113, divider 150.
    //
    // The arm's INTENT was right and is kept — peer activity must not be
    // silently swallowed by an over-broad suppression. What changes is where
    // the activity is answered: the row still RENDERS, and the count it feeds
    // is the events bucket (`countsAsUnreadEvent`, pinned in
    // `unreadCount.test.ts` and at the store level in
    // `unreadOneVariable.test.ts`), not a label that says "messages".
    it("does not label a peer JOIN as an unread MESSAGE, and still renders it", () => {
      setUserNick("vjt");
      const peerJoinFixture: ScrollbackMessage[] = [
        {
          id: 50,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "earlier",
          meta: {},
        },
        {
          id: 51,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_001_000,
          kind: "join",
          sender: "carol",
          body: null,
          meta: {},
        },
      ];
      seedReadCursor("freenode", "#grappa", 50);
      setScrollback({ "freenode #grappa": peerJoinFixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // No message is unread, so there is no messages divider to draw.
      expect(screen.queryByTestId("unread-marker")).toBeNull();
      // ...and the JOIN is still on screen. This is the half that guards
      // against curing the label by dropping the row.
      expect(
        screen.getByTestId("scrollback").querySelector('.scrollback-line[data-msg-id="51"]'),
      ).not.toBeNull();
    });

    // The other side of the same predicate: a peer MESSAGE after the cursor
    // still draws the line, and the JOIN sitting between them does not inflate
    // its number. Without this arm the one above is satisfied by a divider
    // that never appears.
    it("counts only the MESSAGES when a peer JOIN sits in the unread run", () => {
      setUserNick("vjt");
      const mixedFixture: ScrollbackMessage[] = [
        {
          id: 60,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "earlier",
          meta: {},
        },
        {
          id: 61,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_001_000,
          kind: "join",
          sender: "carol",
          body: null,
          meta: {},
        },
        {
          id: 62,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_002_000,
          kind: "privmsg",
          sender: "carol",
          body: "ciao",
          meta: {},
        },
      ];
      seedReadCursor("freenode", "#grappa", 60);
      setScrollback({ "freenode #grappa": mixedFixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(screen.getByTestId("unread-marker")).toHaveTextContent("1 unread message");
      // PLACEMENT is deliberately broader than the count: the line marks where
      // the operator left off, so it goes above the JOIN — which arrived after
      // them — rather than below it, where the JOIN would read as already seen.
      const flow = Array.from(
        screen
          .getByTestId("scrollback")
          .querySelectorAll('[data-testid="unread-marker"], .scrollback-line[data-msg-id]'),
      );
      const markerAt = flow.findIndex((n) => n.getAttribute("data-testid") === "unread-marker");
      expect(flow[markerAt - 1]?.getAttribute("data-msg-id")).toBe("60");
      expect(flow[markerAt + 1]?.getAttribute("data-msg-id")).toBe("61");
    });

    // 🔴 issue 2069 — the ORDERING that made `unread-cursor-cluster.spec.ts`
    // ("focused send collapses the in-pane unread marker immediately") flaky
    // on this branch: 1 red in 5 here, against 10 green in 10 on the base
    // `b7989f4ba`. This arm exists so the e2e is not the only witness to it.
    //
    // `sessionTopId` latches the tail of the FIRST non-empty observation, and
    // anything above it is a live arrival that draws no marker on purpose —
    // the operator watched it land. So when the peer's JOIN falls inside that
    // first observation but their MESSAGE does not, the two regimes disagree:
    //
    //   * BEFORE this slice the divider counted presence rows, so the JOIN on
    //     its own injected a marker reading "1 unread" — which is exactly the
    //     defect this issue is about, and exactly why the e2e went green in
    //     that ordering. The arm above (previously "DOES count peer JOIN row
    //     toward the unread marker") asserted that number verbatim;
    //   * NOW only messages count, the JOIN alone injects nothing, and the
    //     late message is a live arrival — so NO marker is the right answer.
    //
    // The spec's precondition (the peer message is PRE-arrival) was never
    // guaranteed by its own setup; the presence count was masking it. Its cure
    // is to make the precondition true, not to weaken the assertion.
    it("draws no marker when only a peer JOIN precedes the session top and the message lands live", async () => {
      setUserNick("vjt");
      const beforeFocus: ScrollbackMessage[] = [
        {
          id: 70,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "read up to here",
          meta: {},
        },
        {
          id: 71,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_001_000,
          kind: "join",
          sender: "carol",
          body: null,
          meta: {},
        },
      ];
      seedReadCursor("freenode", "#grappa", 70);
      setScrollback({ "freenode #grappa": beforeFocus });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // sessionTopId latches 71, the JOIN — the only unread row, and not a
      // message, so there is no messages divider to draw.
      expect(screen.queryByTestId("unread-marker")).toBeNull();

      // The peer's MESSAGE lands after the latch: above sessionTopId, watched
      // by the operator, therefore live-read. Still no marker.
      setScrollback({
        "freenode #grappa": [
          ...beforeFocus,
          {
            id: 72,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_002_000,
            kind: "privmsg",
            sender: "carol",
            body: "ciao",
            meta: {},
          },
        ],
      });
      await waitFor(() => {
        expect(
          screen.getByTestId("scrollback").querySelector('.scrollback-line[data-msg-id="72"]'),
        ).not.toBeNull();
      });
      expect(screen.queryByTestId("unread-marker")).toBeNull();
    });

    // Mixed-row variant: own JOIN sandwiched between a read msg and an
    // unread peer msg. Marker count should be 1 (the peer msg only) and
    // marker should land BEFORE the peer msg, not before the own JOIN.
    it("excludes own presence rows from count + injection position", () => {
      setUserNick("vjt");
      const mixedFixture: ScrollbackMessage[] = [
        {
          id: 60,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_000_000,
          kind: "privmsg",
          sender: "alice",
          body: "old read msg",
          meta: {},
        },
        // Own JOIN — must NOT be counted, marker must NOT land above it.
        {
          id: 61,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_001_000,
          kind: "join",
          sender: "vjt",
          body: null,
          meta: {},
        },
        // Peer msg — IS unread, marker lands here.
        {
          id: 62,
          network: "freenode",
          channel: "#grappa",
          server_time: 1_700_000_002_000,
          kind: "privmsg",
          sender: "carol",
          body: "new peer msg",
          meta: {},
        },
      ];
      seedReadCursor("freenode", "#grappa", 60);
      setScrollback({ "freenode #grappa": mixedFixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const marker = screen.getByTestId("unread-marker");
      expect(marker).toHaveTextContent("1 unread");
      // Marker must precede the peer msg's line in DOM order, NOT the
      // own JOIN line. Lines are returned in scrollback order; lines[1]
      // is the own JOIN row, lines[2] is the peer msg.
      const lines = screen.getAllByTestId("scrollback-line");
      expect(lines).toHaveLength(3);
      const peerLine = lines[2] as Node;
      const ownJoinLine = lines[1] as Node;
      // Marker → peer msg: peer follows marker.
      expect(
        marker.compareDocumentPosition(peerLine) & Node.DOCUMENT_POSITION_FOLLOWING,
      ).toBeTruthy();
      // Marker after own JOIN: own JOIN precedes marker.
      expect(
        ownJoinLine.compareDocumentPosition(marker) & Node.DOCUMENT_POSITION_FOLLOWING,
      ).toBeTruthy();
    });
  });

  // C7.7: watchlist highlight rendering (MVP: watchlist = own nick only).
  describe("watchlist highlight rendering (C7.7)", () => {
    it("PRIVMSG mentioning own nick gets .scrollback-highlight class", () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "privmsg",
            sender: "alice",
            body: "hey vjt, look at this",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-highlight")).toBe(true);
    });

    it("PRIVMSG NOT mentioning own nick does NOT get .scrollback-highlight", () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "privmsg",
            sender: "alice",
            body: "hello world",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-highlight")).toBe(false);
    });

    it("presence kind (JOIN) does NOT get .scrollback-highlight even if body matches", () => {
      setUserNick("vjt");
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "join",
            sender: "alice",
            body: "vjt",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-highlight")).toBe(false);
    });
  });

  // issue 1481 — the own-row step the notify port has had since #532 C.
  // BOTH classes are asserted here, because both `isMention` and
  // `isHighlight` decided from the body alone; and `.scrollback-mention` is
  // what the below-the-fold mention badge reads off the DOM
  // (`readMentionGeom` → `mentionsBelowViewport`), so it inherits this and
  // does not need a guard of its own.
  describe("own rows never self-highlight (issue 1481)", () => {
    const ownRow = (body: string, sender: string) => ({
      id: 1,
      network: "freenode",
      channel: "#grappa",
      server_time: 1_700_000_000_000,
      kind: "privmsg" as const,
      sender,
      body,
      meta: {},
    });

    it("own PRIVMSG naming own nick gets NEITHER class", () => {
      setUserNick("vjt");
      setScrollback({ "freenode #grappa": [ownRow("vjt: prova", "vjt")] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-mention")).toBe(false);
      expect(line.classList.contains("scrollback-highlight")).toBe(false);
    });

    it("own PRIVMSG carrying a /hilight word gets neither either", () => {
      setUserNick("vjt");
      setHighlightPatternsForTest(["deploy"]);
      setScrollback({ "freenode #grappa": [ownRow("the deploy is done", "vjt")] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-mention")).toBe(false);
      expect(line.classList.contains("scrollback-highlight")).toBe(false);
    });

    it("the sender fold is ASCII — a row sent as VJT is still own", () => {
      setUserNick("vjt");
      setScrollback({ "freenode #grappa": [ownRow("note to self, vjt", "VJT")] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-mention")).toBe(false);
      expect(line.classList.contains("scrollback-highlight")).toBe(false);
    });

    it("a PEER row with the SAME body still gets both classes", () => {
      // Positive control for the three arms above: identical body, different
      // sender. Without it they could pass on a broken render path.
      setUserNick("vjt");
      setScrollback({ "freenode #grappa": [ownRow("vjt: prova", "alice")] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-mention")).toBe(true);
      expect(line.classList.contains("scrollback-highlight")).toBe(true);
    });
  });

  // CP13 — :notice rows with meta.severity === "error" (server-routed
  // failure-class numerics) get the .scrollback-notice-error class so
  // they render red. Non-error severity (or missing meta) → no class,
  // falls back to plain .scrollback-notice rendering.
  describe("notice severity rendering (CP13)", () => {
    const errorNotice: ScrollbackMessage = {
      id: 1,
      network: "freenode",
      channel: "#grappa",
      server_time: 1,
      kind: "notice",
      sender: "irc.test.org",
      body: "Cannot send to channel",
      meta: { numeric: 404, severity: "error" },
    };

    const okNotice: ScrollbackMessage = {
      id: 2,
      network: "freenode",
      channel: "#grappa",
      server_time: 2,
      kind: "notice",
      sender: "irc.test.org",
      body: "Now away",
      meta: { numeric: 306, severity: "ok" },
    };

    const bareNotice: ScrollbackMessage = {
      id: 3,
      network: "freenode",
      channel: "#grappa",
      server_time: 3,
      kind: "notice",
      sender: "ChanServ",
      body: "lock",
      meta: {},
    };

    it("applies .scrollback-notice-error to :notice with meta.severity=error", () => {
      setScrollback({ "freenode #grappa": [errorNotice] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-notice-error")).toBe(true);
      expect(line.classList.contains("scrollback-notice")).toBe(true);
    });

    it("does NOT apply .scrollback-notice-error to :notice with meta.severity=ok", () => {
      setScrollback({ "freenode #grappa": [okNotice] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-notice-error")).toBe(false);
      expect(line.classList.contains("scrollback-notice")).toBe(true);
    });

    it("does NOT apply .scrollback-notice-error to :notice with empty meta", () => {
      setScrollback({ "freenode #grappa": [bareNotice] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.classList.contains("scrollback-notice-error")).toBe(false);
      expect(line.classList.contains("scrollback-notice")).toBe(true);
    });
  });

  // No-silent-drops bucket 1 (2026-05-14, B6.1 reshape): structured
  // raw-event render arms keyed off meta.raw_verb. Server's EventRouter
  // catch-all persists unhandled command verbs as :notice rows on
  // $server with FLAT atom-keyed meta {raw_verb, raw_sender,
  // raw_params}; ScrollbackPane's :notice arm detects raw_verb and
  // routes to renderRawEvent. Per-verb arms localize (cic owns
  // human-readable strings); default arm renders a generic verb +
  // params row so the event is never invisible.
  describe("notice raw-event rendering (no-silent-drops bucket 1 + B6.1)", () => {
    const wallopsRow: ScrollbackMessage = {
      id: 100,
      network: "freenode",
      channel: "$server",
      server_time: 100,
      kind: "notice",
      sender: "vjt",
      body: "network broadcast text",
      meta: {
        raw_verb: "WALLOPS",
        raw_sender: "vjt",
        raw_params: ["network broadcast text"],
      },
    };

    const killRow: ScrollbackMessage = {
      id: 101,
      network: "freenode",
      channel: "$server",
      server_time: 101,
      kind: "notice",
      sender: "oper",
      body: "kill reason",
      meta: {
        raw_verb: "KILL",
        raw_sender: "oper",
        raw_params: ["target_nick", "kill reason"],
      },
    };

    const errorRow: ScrollbackMessage = {
      id: 102,
      network: "freenode",
      channel: "$server",
      server_time: 102,
      kind: "notice",
      sender: "*",
      body: "Closing Link: bad TLS",
      meta: {
        raw_verb: "ERROR",
        raw_sender: "*",
        raw_params: ["Closing Link: bad TLS"],
      },
    };

    const chghostRow: ScrollbackMessage = {
      id: 103,
      network: "freenode",
      channel: "$server",
      server_time: 103,
      kind: "notice",
      sender: "alice",
      body: "newhost.example.com",
      meta: {
        raw_verb: "CHGHOST",
        raw_sender: "alice",
        raw_params: ["newuser", "newhost.example.com"],
      },
    };

    const unknownVendorRow: ScrollbackMessage = {
      id: 104,
      network: "freenode",
      channel: "$server",
      server_time: 104,
      kind: "notice",
      sender: "vjt",
      body: "trailing",
      meta: {
        raw_verb: "BANCHAN",
        raw_sender: "vjt",
        raw_params: ["#secret", "trailing"],
      },
    };

    it("WALLOPS renders 'Wallops from <sender>: <text>'", () => {
      setScrollback({ "freenode $server": [wallopsRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("Wallops from");
      expect(line.textContent).toContain("vjt");
      expect(line.textContent).toContain("network broadcast text");
    });

    it("KILL renders '<oper> killed <target> (<reason>)'", () => {
      setScrollback({ "freenode $server": [killRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("oper");
      expect(line.textContent).toContain("killed");
      expect(line.textContent).toContain("target_nick");
      expect(line.textContent).toContain("kill reason");
    });

    it("ERROR renders 'Server error: <text>'", () => {
      setScrollback({ "freenode $server": [errorRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("Server error:");
      expect(line.textContent).toContain("Closing Link: bad TLS");
    });

    it("CHGHOST renders '<sender> changed host to <user>@<host>'", () => {
      setScrollback({ "freenode $server": [chghostRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("alice");
      expect(line.textContent).toContain("changed host to");
      expect(line.textContent).toContain("newuser@newhost.example.com");
    });

    it("unknown vendor verb falls through to generic '<sender> VERB params' render", () => {
      setScrollback({ "freenode $server": [unknownVendorRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      // Generic arm puts verb + params after sender; no localized prefix.
      expect(line.textContent).toContain("vjt");
      expect(line.textContent).toContain("BANCHAN");
      expect(line.textContent).toContain("#secret");
      expect(line.textContent).toContain("trailing");
    });

    // No-silent-drops bucket 2: inbound INVITE rendering with [Join]
    // CTA. Wire shape: `:vjt INVITE grappa :#sbiffo`. params =
    // ["grappa" (own_nick), "#sbiffo" (channel)].
    const inviteRow: ScrollbackMessage = {
      id: 105,
      network: "freenode",
      channel: "$server",
      server_time: 105,
      kind: "notice",
      sender: "vjt",
      body: "#sbiffo",
      meta: {
        raw_verb: "INVITE",
        raw_sender: "vjt",
        raw_params: ["grappa", "#sbiffo"],
      },
    };

    const malformedInviteRow: ScrollbackMessage = {
      id: 106,
      network: "freenode",
      channel: "$server",
      server_time: 106,
      kind: "notice",
      sender: "vjt",
      body: "weird",
      meta: {
        // Missing channel-prefix on params[1] — defensive arm.
        raw_verb: "INVITE",
        raw_sender: "vjt",
        raw_params: ["grappa", "weird"],
      },
    };

    it("INVITE renders '<sender> invited you to <chan> [Join]' button", () => {
      setScrollback({ "freenode $server": [inviteRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("vjt");
      expect(line.textContent).toContain("invited you to");
      expect(line.textContent).toContain("#sbiffo");
      const btn = line.querySelector(".scrollback-invite-join") as HTMLButtonElement;
      expect(btn).not.toBeNull();
      expect(btn.textContent).toContain("Join");
      // #740 — wears the shared inline-button reset beside its own class.
      expect(btn.classList.contains("scrollback-inline-button")).toBe(true);
    });

    it("INVITE [Join] click invokes postJoin + setSelectedChannel", async () => {
      mockPostJoin.mockClear();
      mockSetSelectedChannel.mockClear();
      setScrollback({ "freenode $server": [inviteRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const btn = document.querySelector(".scrollback-invite-join") as HTMLButtonElement;
      btn.click();
      await waitFor(() => {
        expect(mockPostJoin).toHaveBeenCalledWith("test-token", "freenode", "#sbiffo", null);
        expect(mockSetSelectedChannel).toHaveBeenCalledWith({
          networkSlug: "freenode",
          channelName: "#sbiffo",
          kind: "channel",
        });
      });
    });

    // #799 — a pre-#537 INVITE row still carries a mixed-case `params[1]`:
    // the ingress fold (EventRouter's `:invite` clause) IS the #537 fix, and
    // per the #525 posture `refold_identifiers_ascii` does NOT rewrite stored
    // values. Selection and `window_states` are keyed FOLDED, so focusing the
    // raw name opens a phantom pane the sidebar can't match. Same split as
    // every sibling (channelJoin.switchTo, compose.ts /join, DirectoryPane):
    // the KEY folds, the wire argument stays RAW.
    //
    // The folded expectation is a LITERAL, not `canonicalChannel(...)` —
    // routing both sides through the same helper would stay green if the
    // helper itself regressed. `#Sbiffo` → `#sbiffo` is the whole contract.
    const mixedCaseInviteRow: ScrollbackMessage = {
      ...inviteRow,
      id: 107,
      server_time: 107,
      body: "#Sbiffo",
      meta: {
        raw_verb: "INVITE",
        raw_sender: "vjt",
        raw_params: ["grappa", "#Sbiffo"],
      },
    };

    it("INVITE [Join] focuses the FOLDED channel while postJoin gets the RAW one (#799)", async () => {
      mockPostJoin.mockClear();
      mockSetSelectedChannel.mockClear();
      setScrollback({ "freenode $server": [mixedCaseInviteRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const btn = document.querySelector(".scrollback-invite-join") as HTMLButtonElement;
      btn.click();
      await waitFor(() => {
        expect(mockSetSelectedChannel).toHaveBeenCalledWith({
          networkSlug: "freenode",
          channelName: "#sbiffo",
          kind: "channel",
        });
      });
      // The wire keeps the invite's spelling — the ircd does its own
      // casemapping, and cic never rewrites an outbound target.
      expect(mockPostJoin).toHaveBeenCalledWith("test-token", "freenode", "#Sbiffo", null);
    });

    it("INVITE row renders the RAW channel spelling as its label (#799)", () => {
      setScrollback({ "freenode $server": [mixedCaseInviteRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      expect(screen.getByTestId("scrollback-line").textContent).toContain("#Sbiffo");
    });

    it("INVITE with malformed channel param falls through to generic render (no [Join])", () => {
      setScrollback({ "freenode $server": [malformedInviteRow] });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      // Generic arm: verb + params, no [Join] button.
      expect(line.textContent).toContain("INVITE");
      expect(line.querySelector(".scrollback-invite-join")).toBeNull();
    });
  });

  // #569 — numeric rows (meta.numeric, no raw_verb) render the WHOLE
  // param list, not just the trailing param. #424 already persists the
  // full list in meta.raw_params; the client discarded it, so every
  // numeric with a middle-param payload showed only its trailing token
  // (a column of `-1` for STATS Q-lines, an invisible cloak for 396).
  // raw_params[0] is the recipient's own nick on virtually every numeric
  // and is dropped, not printed. Per-numeric pretty arms grow
  // incrementally; the default joins the surviving params.
  describe("notice numeric raw-params rendering (#569)", () => {
    // Libera, 396 RPL_HOSTHIDDEN — the cloak is a MIDDLE param.
    // Wire: `:molybdenum.libera.chat 396 vjt-claude user/vjt-claude
    //        :is now your hidden host (set by services.)`
    const hostHiddenRow: ScrollbackMessage = {
      id: 300,
      network: "libera",
      channel: "$server",
      server_time: 300,
      kind: "notice",
      sender: "molybdenum.libera.chat",
      body: "is now your hidden host (set by services.)",
      meta: {
        numeric: 396,
        severity: "ok",
        raw_params: ["vjt-claude", "user/vjt-claude", "is now your hidden host (set by services.)"],
      },
    };

    // Azzurra/bahamut, 217 RPL_STATSQLINE — the Q-line mask is a MIDDLE
    // param; the trailing is bahamut's BAD_CONF_CLASS `-1`.
    const statsQLineRow: ScrollbackMessage = {
      id: 301,
      network: "azzurra",
      channel: "$server",
      server_time: 301,
      kind: "notice",
      sender: "irc.azzurra.net",
      body: "-1",
      meta: {
        numeric: 217,
        severity: "ok",
        raw_params: ["mynick", "Q", "spamming", "*", "*.evil.example", "0", "-1"],
      },
    };

    // A generic numeric whose own-nick at raw_params[0] is a distinctive
    // token that must NOT survive to the rendered row.
    const ownNickDropRow: ScrollbackMessage = {
      id: 302,
      network: "libera",
      channel: "$server",
      server_time: 302,
      kind: "notice",
      sender: "irc.example.net",
      body: "trailing-text",
      meta: {
        numeric: 999,
        severity: "ok",
        raw_params: ["ownnick123", "payload-here", "trailing-text"],
      },
    };

    // Pre-#424 backfill / malformed numeric: meta.numeric present but no
    // raw_params. Must still render the trailing body (graceful
    // degradation), never crash or blank the row.
    const backfillNumericRow: ScrollbackMessage = {
      id: 303,
      network: "libera",
      channel: "$server",
      server_time: 303,
      kind: "notice",
      sender: "irc.example.net",
      body: "Highest connection count: 42",
      meta: {
        numeric: 250,
        severity: "ok",
      },
    };

    it("396 RPL_HOSTHIDDEN renders the cloak host (a middle param)", () => {
      setScrollback({ "libera $server": [hostHiddenRow] });
      render(() => <ScrollbackPane networkSlug="libera" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("user/vjt-claude");
      expect(line.textContent).toContain("is now your hidden host");
    });

    it("217 RPL_STATSQLINE renders the Q-line mask, not just the trailing -1", () => {
      setScrollback({ "azzurra $server": [statsQLineRow] });
      render(() => <ScrollbackPane networkSlug="azzurra" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("*.evil.example");
      expect(line.textContent).toContain("Q");
    });

    it("drops raw_params[0] (the recipient's own nick) from the rendered row", () => {
      setScrollback({ "libera $server": [ownNickDropRow] });
      render(() => <ScrollbackPane networkSlug="libera" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).not.toContain("ownnick123");
      expect(line.textContent).toContain("payload-here");
      expect(line.textContent).toContain("trailing-text");
    });

    it("numeric with no raw_params (backfill) falls back to the trailing body", () => {
      setScrollback({ "libera $server": [backfillNumericRow] });
      render(() => <ScrollbackPane networkSlug="libera" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("Highest connection count: 42");
    });

    // #455 per-surface ruling: numerics are a server-generated surface, so
    // the textual-emphasis layer stays OFF (like the ERROR / server_event /
    // generic-numeric arms — server structural text is where snake_case /
    // path / mask junk concentrates). A payload token wrapped in *…* must
    // render as plain text, never a .scrollback-mirc-bold emphasis span.
    const emphasisMarkerNumericRow: ScrollbackMessage = {
      id: 304,
      network: "libera",
      channel: "$server",
      server_time: 304,
      kind: "notice",
      sender: "irc.example.net",
      body: "trailing",
      meta: {
        numeric: 247,
        severity: "ok",
        raw_params: ["mynick", "*spam*", "trailing"],
      },
    };

    it("does NOT apply textual emphasis to numeric payloads (#455 server surface)", () => {
      setScrollback({ "libera $server": [emphasisMarkerNumericRow] });
      render(() => <ScrollbackPane networkSlug="libera" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      // Emphasis OFF: the *spam* token stays plain text, not a bold span.
      expect(line.querySelector(".scrollback-mirc-bold")).toBeNull();
      // The marker chars stay visible regardless (textContent guard).
      expect(line.textContent).toContain("*spam*");
    });
  });

  // No-silent-drops B6.11 (HIGH-7): :server_event typed kind for the
  // EventRouter catch-all. Pre-flip these arrived as `notice +
  // raw_verb`; both flows render via `renderRawEvent`. The
  // `case "server_event"` arm in ScrollbackPane delegates the same
  // way as the legacy `case "notice"` arm so per-verb pretty-render
  // (WALLOPS / KILL / ERROR / CHGHOST / INVITE) works identically.
  // Migration backfills historical rows; new rows arrive with the
  // typed kind.
  // issue 2430 — the recipient-only notice that end-to-end encrypted
  // messages from a peer were never read (they expired in the offline
  // queue, or it refused them). The server writes a typed row and no body;
  // the words are ours. It sits in the peer's query window.
  describe("e2e undeliverable notice (issue 2430)", () => {
    const notice = (count: number): ScrollbackMessage => ({
      id: 300,
      network: "azzurra",
      channel: "alice",
      server_time: 300,
      kind: "server_event",
      sender: "Alice",
      body: null,
      meta: { e2e_undeliverable: count },
    });

    it("says who sent how many, in the peer's query window", () => {
      setScrollback({ "azzurra alice": [notice(3)] });
      render(() => <ScrollbackPane networkSlug="azzurra" channelName="alice" kind="query" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.querySelector('[data-testid="e2e-undeliverable"]')).not.toBeNull();
      expect(line).toHaveTextContent(
        "Alice sent you 3 encrypted messages that cannot be read here",
      );
    });

    it("counts one in the singular", () => {
      setScrollback({ "azzurra alice": [notice(1)] });
      render(() => <ScrollbackPane networkSlug="azzurra" channelName="alice" kind="query" />);
      expect(screen.getByTestId("scrollback-line")).toHaveTextContent(
        "Alice sent you 1 encrypted message that cannot be read here",
      );
    });

    // issue 2454 — since wire v2 the row names the device that missed the
    // messages (`meta.e2e_device`, its id), one row per device, in a query
    // window every browser of the user shows. Only this browser's own
    // device's row is "here"; a sibling's names that device, as the rail
    // names a device (by its id: a device has no name). A row without the
    // key (written before wire v2) stays "here".
    describe("on a device (issue 2454)", () => {
      const OWN = "b3duZGV2aWM";
      const SIBLING = "c2libGluZzE";
      const onDevice = (count: number, device: string): ScrollbackMessage => {
        const row = notice(count);
        return { ...row, meta: { ...row.meta, e2e_device: device } };
      };

      afterEach(() => setOwnDevices({}));

      it("a sibling device's row names that device, not here", () => {
        setOwnDevices({ azzurra: OWN });
        setScrollback({ "azzurra alice": [onDevice(3, SIBLING)] });
        render(() => <ScrollbackPane networkSlug="azzurra" channelName="alice" kind="query" />);
        const notice_ = screen.getByTestId("e2e-undeliverable");
        expect(notice_).toHaveTextContent(
          `Alice sent you 3 encrypted messages that cannot be read on your device ${SIBLING}`,
        );
        expect(notice_.querySelector("code")).toHaveTextContent(SIBLING);
        expect(notice_).not.toHaveTextContent("here");
      });

      it("this browser's own device's row is here", () => {
        setOwnDevices({ azzurra: OWN });
        setScrollback({ "azzurra alice": [onDevice(2, OWN)] });
        render(() => <ScrollbackPane networkSlug="azzurra" channelName="alice" kind="query" />);
        expect(screen.getByTestId("e2e-undeliverable")).toHaveTextContent(
          "Alice sent you 2 encrypted messages that cannot be read here",
        );
      });

      it("with this browser's device not known (yet, or none here), names the device: never a false here", () => {
        setScrollback({ "azzurra alice": [onDevice(1, OWN)] });
        render(() => <ScrollbackPane networkSlug="azzurra" channelName="alice" kind="query" />);
        expect(screen.getByTestId("e2e-undeliverable")).toHaveTextContent(
          `Alice sent you 1 encrypted message that cannot be read on your device ${OWN}`,
        );
      });

      it("turns here once the sync names this browser's device, on the row already shown", () => {
        setScrollback({
          "azzurra alice": [onDevice(1, OWN), { ...onDevice(1, SIBLING), id: 301 }],
        });
        render(() => <ScrollbackPane networkSlug="azzurra" channelName="alice" kind="query" />);
        const texts = () =>
          screen
            .getAllByTestId("e2e-undeliverable")
            .map((n) => (n.textContent ?? "").replace(/\s+/g, " ").trim());
        expect(texts()).toEqual([
          `*** Alice sent you 1 encrypted message that cannot be read on your device ${OWN}`,
          `*** Alice sent you 1 encrypted message that cannot be read on your device ${SIBLING}`,
        ]);

        setOwnDevices({ azzurra: OWN });

        expect(texts()).toEqual([
          "*** Alice sent you 1 encrypted message that cannot be read here",
          `*** Alice sent you 1 encrypted message that cannot be read on your device ${SIBLING}`,
        ]);
      });

      it("a row with no device (before wire v2) is here whatever this browser's device is", () => {
        setOwnDevices({ azzurra: OWN });
        setScrollback({ "azzurra alice": [notice(2)] });
        render(() => <ScrollbackPane networkSlug="azzurra" channelName="alice" kind="query" />);
        expect(screen.getByTestId("e2e-undeliverable")).toHaveTextContent(
          "Alice sent you 2 encrypted messages that cannot be read here",
        );
      });
    });
  });

  describe("a row that grappa wrote (issue 362)", () => {
    const row = (event: Record<string, unknown>): string | null => {
      setScrollback({
        "azzurra alice": [
          {
            id: 210,
            network: "azzurra",
            channel: "alice",
            server_time: 210,
            kind: "server_event",
            sender: "*",
            body: "the English of the server",
            meta: { event },
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="azzurra" channelName="alice" kind="query" />);
      return screen.getByTestId("scrollback-line").textContent;
    };

    it("is written from its code", () => {
      expect(row({ code: "dcc_expired", nick: "alice", file: "a.zip" })).toContain(
        `alice's offer of "a.zip" expired unanswered`,
      );
    });

    it("shows the body when the code is unknown", () => {
      expect(row({ code: "dcc_from_the_future", nick: "alice" })).toContain(
        "the English of the server",
      );
    });
  });

  describe("server_event raw-event rendering (B6.11 HIGH-7)", () => {
    it("kind=server_event with raw_verb=WALLOPS renders 'Wallops from <sender>: <text>'", () => {
      setScrollback({
        "freenode $server": [
          {
            id: 200,
            network: "freenode",
            channel: "$server",
            server_time: 200,
            kind: "server_event",
            sender: "vjt",
            body: "network broadcast text",
            meta: {
              raw_verb: "WALLOPS",
              raw_sender: "vjt",
              raw_params: ["network broadcast text"],
            },
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("Wallops from");
      expect(line.textContent).toContain("vjt");
      expect(line.textContent).toContain("network broadcast text");
    });

    it("kind=server_event with raw_verb=KILL renders kill summary", () => {
      setScrollback({
        "freenode $server": [
          {
            id: 201,
            network: "freenode",
            channel: "$server",
            server_time: 201,
            kind: "server_event",
            sender: "oper",
            body: "kill reason",
            meta: {
              raw_verb: "KILL",
              raw_sender: "oper",
              raw_params: ["target_nick", "kill reason"],
            },
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("oper");
      expect(line.textContent).toContain("killed");
      expect(line.textContent).toContain("target_nick");
      expect(line.textContent).toContain("kill reason");
    });

    it("kind=server_event with raw_verb=INVITE renders [Join] CTA", () => {
      setScrollback({
        "freenode $server": [
          {
            id: 202,
            network: "freenode",
            channel: "$server",
            server_time: 202,
            kind: "server_event",
            sender: "vjt",
            body: "#sbiffo",
            meta: {
              raw_verb: "INVITE",
              raw_sender: "vjt",
              raw_params: ["grappa", "#sbiffo"],
            },
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("invited you to");
      expect(line.textContent).toContain("#sbiffo");
      const btn = line.querySelector(".scrollback-invite-join") as HTMLButtonElement;
      expect(btn).not.toBeNull();
      expect(btn.textContent).toContain("Join");
    });

    it("kind=server_event without raw_verb falls back to body render (defensive)", () => {
      setScrollback({
        "freenode $server": [
          {
            id: 203,
            network: "freenode",
            channel: "$server",
            server_time: 203,
            kind: "server_event",
            sender: "weirdsender",
            body: "naked body — meta missing raw_verb",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("weirdsender");
      expect(line.textContent).toContain("naked body — meta missing raw_verb");
    });

    // issue 1832 — the connect-time MOTD burst is persisted `:server_event`
    // so it counts in the low `events` tier. That only holds up if the lines
    // stay READABLE in $server, which is the entire reason the server keeps
    // them instead of dropping them: `:server_event` is outside the server's
    // `@body_required_kinds`, which makes the body OPTIONAL, not forbidden.
    // The row shape here is the real one EventRouter writes — sender = server
    // hostname, `meta.sender_kind`, NO raw_verb — not the synthetic empty
    // meta of the defensive case above.
    it("kind=server_event MOTD row (sender_kind, no raw_verb) still shows the MOTD text", () => {
      setScrollback({
        "freenode $server": [
          {
            id: 205,
            network: "freenode",
            channel: "$server",
            server_time: 205,
            kind: "server_event",
            sender: "irc.azzurra.chat",
            body: "- Benvenuto su Azzurra IRC Network",
            meta: { sender_kind: "server" },
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("irc.azzurra.chat");
      expect(line.textContent).toContain("- Benvenuto su Azzurra IRC Network");
    });

    // A MOTD banner is very often mIRC-coloured ASCII art. The arm renders
    // through <MircBody> without the #455 emphasis layer, so the colour runs
    // must survive as spans while the control bytes never reach the text.
    it("kind=server_event MOTD row keeps mIRC colour runs out of the text", () => {
      setScrollback({
        "freenode $server": [
          {
            id: 206,
            network: "freenode",
            channel: "$server",
            server_time: 206,
            kind: "server_event",
            sender: "irc.azzurra.chat",
            body: "\x0304red banner\x0F plain",
            meta: { sender_kind: "server" },
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.textContent).toContain("red banner");
      expect(line.textContent).toContain("plain");
      expect(line.textContent).not.toContain("\x03");
    });

    it("kind=server_event row gets scrollback-presence + scrollback-muted classes", () => {
      setScrollback({
        "freenode $server": [
          {
            id: 204,
            network: "freenode",
            channel: "$server",
            server_time: 204,
            kind: "server_event",
            sender: "vjt",
            body: "WALLOPS",
            meta: {
              raw_verb: "WALLOPS",
              raw_sender: "vjt",
              raw_params: ["WALLOPS"],
            },
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="$server" kind="channel" />);
      const line = screen.getByTestId("scrollback-line");
      expect(line.className).toContain("scrollback-presence");
      expect(line.className).toContain("scrollback-muted");
    });
  });

  // No-silent-drops bucket 4 (2026-05-14): clickable URLs in scrollback
  // bodies. linkify() splits each mIRC Run's text into text + url
  // segments; renderRun emits <a href target="_blank" rel="noopener
  // noreferrer"> for url segments. mIRC formatting + linkification
  // compose -- a URL inside a bold/colored run inherits the run's
  // formatting via CSS `color: inherit`.
  describe("clickable URLs in scrollback (no-silent-drops bucket 4)", () => {
    it("PRIVMSG with https URL renders <a href target=_blank rel=noopener noreferrer>", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "check https://example.com please",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      expect(link).not.toBeNull();
      expect(link.href).toBe("https://example.com/");
      expect(link.target).toBe("_blank");
      expect(link.rel).toBe("noopener noreferrer");
      expect(link.textContent).toBe("https://example.com");
    });

    it("bare-domain www. renders link with https:// prepended", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "bob",
            body: "visit www.example.com",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      expect(link).not.toBeNull();
      expect(link.href).toBe("https://www.example.com/");
      expect(link.textContent).toBe("www.example.com");
    });

    it("plain-text body (no URL) renders no <a> elements", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "no URL here",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      expect(document.querySelector(".scrollback-link")).toBeNull();
    });

    it("trailing punctuation is excluded from the URL", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "see https://example.com.",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      expect(link.textContent).toBe("https://example.com");
      // The trailing "." remains in surrounding text -- assert via the
      // bodyEl's textContent including the "." but not inside the link.
      const bodyEl = document.querySelector(".scrollback-body");
      expect(bodyEl?.textContent).toContain("https://example.com.");
    });
  });

  // Media-link cluster (2026-06-11): same-origin upload URLs are
  // in-PWA-scope — iOS standalone navigates them IN PLACE (raw media
  // doc, no chrome, return reloads cic). classifyMediaLink-accepted
  // links get a click intercept that opens the in-app viewer instead;
  // everything else keeps the plain target=_blank anchor untouched.
  describe("media links open the in-app viewer (media-link cluster)", () => {
    beforeEach(() => {
      closeMediaViewer();
      closeAudio();
    });

    it("📸-prefixed same-origin upload URL: click is intercepted and opens the viewer", () => {
      const href = `${window.location.origin}/uploads/abcdefghijklmnopqrstuvwxyz`;
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: `📸 ${href}`,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      expect(link).not.toBeNull();
      expect(link.classList.contains("scrollback-media-link")).toBe(true);
      const ev = new MouseEvent("click", { bubbles: true, cancelable: true });
      link.dispatchEvent(ev);
      expect(ev.defaultPrevented).toBe(true);
      expect(mediaViewerState()).toEqual({ href, kind: "image" });
    });

    it("🎬-prefixed same-origin upload URL opens the viewer with video kind", () => {
      const href = `${window.location.origin}/uploads/zyxwvutsrqponmlkjihgfedcba`;
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "bob",
            body: `🎬 ${href}`,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      const ev = new MouseEvent("click", { bubbles: true, cancelable: true });
      link.dispatchEvent(ev);
      expect(mediaViewerState()).toEqual({ href, kind: "video" });
    });

    it("🎵-prefixed same-origin upload URL opens the docked mini-player, NOT the modal", () => {
      const href = `${window.location.origin}/uploads/mmmmmmmmmmmmmmmmmmmmmmmmmm`;
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "bob",
            body: `🎵 ${href}`,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      const ev = new MouseEvent("click", { bubbles: true, cancelable: true });
      link.dispatchEvent(ev);
      // Audio routes to the non-modal docked player; the image/video
      // viewer modal stays closed. `label: null` (#682) is the honest answer
      // for a pasted link: cic sees a slug-only href and has no title to
      // caption it with — only a picked radio station carries a name.
      expect(activeAudio()).toEqual({ href, label: null });
      expect(mediaViewerState()).toBeNull();
    });

    it("modifier-click (cmd/ctrl) is NOT intercepted — browser new-tab semantics stand", () => {
      const href = `${window.location.origin}/uploads/abcdefghijklmnopqrstuvwxyz`;
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: `📸 ${href}`,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      const ev = new MouseEvent("click", { bubbles: true, cancelable: true, ctrlKey: true });
      // Record whether the component handler preventDefault'd, then
      // suppress the default ourselves so jsdom doesn't attempt a real
      // navigation (document bubble listener runs after the anchor's).
      let preventedByHandler: boolean | null = null;
      const recorder = (e: Event) => {
        preventedByHandler = e.defaultPrevented;
        e.preventDefault();
      };
      document.addEventListener("click", recorder);
      link.dispatchEvent(ev);
      document.removeEventListener("click", recorder);
      expect(preventedByHandler).toBe(false);
      expect(mediaViewerState()).toBeNull();
    });

    it("plain web link is NOT media-classified — anchor keeps default behavior", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "check https://example.com please",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      expect(link.classList.contains("scrollback-media-link")).toBe(false);
      expect(mediaViewerState()).toBeNull();
    });

    // #1240 — a cross-origin image link IS intercepted now, and the
    // viewer gets the href UNCHANGED (never re-rooted onto the page
    // origin, which would 404 the foreign host). Pre-#1240 this asserted
    // the opposite; the CSP `img-src https:` widening ships with it, so
    // the modal renders instead of opening empty.
    it("cross-origin image URL (litterbox host) opens the viewer with the href unchanged", () => {
      const href = "https://litter.catbox.moe/abc.png";
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: `📸 ${href}`,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      expect(link.classList.contains("scrollback-media-link")).toBe(true);

      link.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
      expect(mediaViewerState()).toEqual({ kind: "image", href });
    });

    it("cross-origin http image URL is NOT intercepted (mixed content on the https page)", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "📸 http://litter.catbox.moe/abc.png",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const link = document.querySelector(".scrollback-link") as HTMLAnchorElement;
      expect(link.classList.contains("scrollback-media-link")).toBe(false);
    });
  });

  // Review fix (2026-06-11): the in-place-navigation bug class covers
  // EVERY same-host link, not just modal-viewable media. 📄 document
  // uploads (classifyMediaLink deliberately rejects them — no PDF
  // rendering in the modal) and emoji-split-run fallbacks keep the
  // plain anchor, which iOS standalone navigates IN PLACE. Those
  // clicks delegate to the shared escape handler instead (no-op on
  // every other platform — pinned in platform.test.ts).
  describe("same-host non-media links escape the iOS-standalone PWA", () => {
    const seed = (body: string) => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      return document.querySelector(".scrollback-link") as HTMLAnchorElement;
    };

    beforeEach(() => {
      mockMaybeEscapePwaClick.mockClear();
    });

    it("📄 same-host doc upload link: plain click delegates to the escape handler, href untouched", () => {
      const href = `${window.location.origin}/uploads/abcdefghijklmnopqrstuvwxyz`;
      const link = seed(`📄 ${href}`);
      expect(link.classList.contains("scrollback-media-link")).toBe(false);
      expect(link.getAttribute("href")).toBe(href);
      const ev = new MouseEvent("click", { bubbles: true, cancelable: true });
      link.dispatchEvent(ev);
      expect(mockMaybeEscapePwaClick).toHaveBeenCalledTimes(1);
      expect(mockMaybeEscapePwaClick.mock.calls[0]?.[1]).toBe(href);
    });

    it("historical http:// same-host link: handler receives the page-origin-rooted href", () => {
      // Pre-fix prod minted http:// upload URLs (Endpoint url: had no
      // scheme); the escape must hand Safari the live https URL, not
      // the mixed-content one. Same re-rooting contract as the viewer.
      const httpHref = `http://${window.location.host}/uploads/abcdefghijklmnopqrstuvwxyz`;
      const link = seed(`📄 ${httpHref}`);
      const ev = new MouseEvent("click", { bubbles: true, cancelable: true });
      link.dispatchEvent(ev);
      expect(mockMaybeEscapePwaClick.mock.calls[0]?.[1]).toBe(
        `${window.location.origin}/uploads/abcdefghijklmnopqrstuvwxyz`,
      );
    });

    it("cross-host link: click is NOT delegated — out-of-scope already opens correctly", () => {
      const link = seed("docs at https://example.com/page");
      let preventedByHandler: boolean | null = null;
      const recorder = (e: Event) => {
        preventedByHandler = e.defaultPrevented;
        e.preventDefault();
      };
      document.addEventListener("click", recorder);
      link.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
      document.removeEventListener("click", recorder);
      expect(mockMaybeEscapePwaClick).not.toHaveBeenCalled();
      expect(preventedByHandler).toBe(false);
    });
  });

  // CP13 S10 — mIRC formatting: privmsg/notice/action bodies render
  // through parseMircFormat so bold/color/etc. produce per-Run <span>s.
  describe("mIRC body formatting (CP13 S10)", () => {
    it("renders a plain body as a single span (fast path)", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "hello world",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const bodyEl = document.querySelector(".scrollback-body");
      // One <span> for the single Run.
      expect(bodyEl?.querySelectorAll("span").length).toBe(1);
      expect(bodyEl?.textContent).toBe("hello world");
    });

    it("renders bold-bracketed body as multi-span with .scrollback-mirc-bold", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "a\x02bold\x02c",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const bodyEl = document.querySelector(".scrollback-body");
      const spans = bodyEl?.querySelectorAll("span");
      expect(spans?.length).toBe(3);
      expect(spans?.[1]?.classList.contains("scrollback-mirc-bold")).toBe(true);
      expect(spans?.[1]?.textContent).toBe("bold");
      expect(spans?.[0]?.classList.contains("scrollback-mirc-bold")).toBe(false);
    });

    it("renders fg color via inline style", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "\x034red\x03",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const bodyEl = document.querySelector(".scrollback-body");
      const colored = bodyEl?.querySelector("span") as HTMLElement | null | undefined;
      // mIRC color 4 = red (#ff0000); jsdom parses inline style.
      expect(colored?.style.color).toBe("rgb(255, 0, 0)");
    });

    it("renders \\x1e strikethrough with .scrollback-mirc-strikethrough", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "a\x1egone\x1eb",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const spans = document.querySelector(".scrollback-body")?.querySelectorAll("span");
      expect(spans?.[1]?.classList.contains("scrollback-mirc-strikethrough")).toBe(true);
      expect(spans?.[1]?.textContent).toBe("gone");
      expect(spans?.[0]?.classList.contains("scrollback-mirc-strikethrough")).toBe(false);
    });

    it("renders \\x11 monospace with .scrollback-mirc-monospace", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "\x11code()\x11",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const span = document.querySelector(".scrollback-body span") as HTMLElement | null;
      expect(span?.classList.contains("scrollback-mirc-monospace")).toBe(true);
      expect(span?.textContent).toBe("code()");
    });

    it("renders \\x04 hex fg color via inline style", () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "\x04ff8800orange\x04",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const colored = document.querySelector(".scrollback-body span") as HTMLElement | null;
      // #ff8800 → jsdom rgb.
      expect(colored?.style.color).toBe("rgb(255, 136, 0)");
      expect(colored?.textContent).toBe("orange");
    });
  });

  // UX-4 bucket K (2026-05-19) — canonical window-activation scroll.
  // Two activation triggers (selectedChannel change + visibility false→
  // true) converge on the same `scrollToActivation` routine: marker
  // present → scrollIntoView({block: "center"}); no marker → snap to
  // tail. The selectedChannel-change branch is already exercised
  // indirectly by other tests via initial render; this block focuses
  // on the new visibility-return trigger.
  describe("scroll-on-activate canonical (bucket K)", () => {
    // jsdom does not implement Element.prototype.scrollIntoView; the
    // production code optional-chains the call (`?.({block:...})`) but
    // tests need a spy on the property to verify the routine fired.
    // Polyfill + restore per test so the spy doesn't leak between
    // tests in the suite.
    let scrollIntoViewSpy: ReturnType<typeof vi.fn>;

    beforeEach(() => {
      scrollIntoViewSpy = vi.fn();
      // Element.prototype assignment so every node (including
      // dynamically-rendered <For> children) inherits the spy.
      // biome-ignore lint/suspicious/noExplicitAny: jsdom Element type compat
      (Element.prototype as any).scrollIntoView = scrollIntoViewSpy;
    });

    it("visibility false→true on a window with NO unread marker snaps scrollTop to scrollHeight", async () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);

      // Initial mount: prev === undefined, no visibility-trigger fire.
      // Drive false then true so the createEffect sees a real
      // false→true transition and calls scrollToActivation.
      setDocVisible(false);
      setDocVisible(true);

      // queueMicrotask delays the DOM read+write; wait for it to flush.
      await new Promise((r) => queueMicrotask(() => r(undefined)));

      // No marker → the routine's tail path, which since #2031 is the shared
      // `scrollToTail` and no longer an inline `scrollTop = scrollHeight` branch.
      //
      // ⚠️ What this assertion actually pins is WEAKER than the title says, and
      // it pre-dates #2031: `scrollToActivation` defers into rAF×2 while this
      // waits ONE microtask, so a green here means "nothing has been written
      // YET" rather than "the tail path was taken instead of the marker's".
      // Named rather than rewritten — correcting it is a change to what this
      // test measures, and it does not ride in on #2031's back.
      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
      // atBottom branch sets atBottom=true → scroll-to-bottom button hidden.
      expect(screen.queryByTestId("scroll-to-bottom")).toBeNull();
    });

    it("visibility true→true (no transition) does NOT re-fire the activation routine", async () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);

      // Same value: createEffect's `on(isDocumentVisible, ...)` only
      // fires when the tracked signal actually changes. Solid de-dupes
      // identical values; re-setting true is a no-op.
      setDocVisible(true);
      await new Promise((r) => queueMicrotask(() => r(undefined)));

      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
    });

    it("initial mount does NOT trigger the visibility-activation routine (prev === undefined guard)", async () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await new Promise((r) => queueMicrotask(() => r(undefined)));

      // On initial mount, `on(isDocumentVisible, (visible, prev) =>
      // { if (prev === undefined) return; ... })` short-circuits.
      // The length-effect handles initial render scroll; the
      // visibility-activation effect is dormant until a real
      // transition fires.
      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
    });

    it("visibility true→false does NOT trigger the routine (only false→true edge fires)", async () => {
      setScrollback({
        "freenode #grappa": [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      // Drive an explicit true→false transition. selection.ts owns
      // this edge (cursor settle); ScrollbackPane's activation effect
      // is silent here.
      setDocVisible(false);
      await new Promise((r) => queueMicrotask(() => r(undefined)));

      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
    });

    // #130 — content flicker on window activation. The activation scroll
    // lands inside a double-rAF (geometry is only correct after Solid
    // commits the new <For> rows AND layout settles — see the
    // scrollToActivation doc comment), which is necessarily AFTER the
    // browser has already painted the swapped-in content at the OLD
    // preserved scrollTop. The user sees the content render, then jump.
    // Fix: hide the scrollback container synchronously at activation
    // (pre-paint) and reveal it only once the deferred scroll has
    // settled — the wrong-scroll frame is never shown.
    it("#130: hides the scrollback until the activation scroll settles, then reveals it", async () => {
      // Drive rAF manually so we can observe the hidden window between
      // the synchronous activation and the deferred scroll settle.
      const rafQueue: FrameRequestCallback[] = [];
      const rafSpy = vi
        .spyOn(globalThis, "requestAnimationFrame")
        .mockImplementation((cb: FrameRequestCallback) => {
          rafQueue.push(cb);
          return rafQueue.length;
        });
      const flushRaf = (): void => {
        // Drain nested rAFs (scrollToActivation schedules an inner rAF
        // from inside the outer one) until quiescent.
        for (let i = 0; i < 8 && rafQueue.length > 0; i++) {
          const cbs = rafQueue.splice(0);
          for (const cb of cbs) cb(0);
        }
      };
      try {
        setScrollback({
          "freenode #grappa": [
            {
              id: 1,
              network: "freenode",
              channel: "#grappa",
              server_time: 1,
              kind: "privmsg",
              sender: "alice",
              body: "hello",
              meta: {},
            },
          ],
        });
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const pane = screen.getByTestId("scrollback");

        // Drain the mount-time rAFs (measureOverflow / length-effect) so
        // the queue only holds the activation rAFs after we trigger it.
        flushRaf();

        // Activation: visibility false→true converges on scrollToActivation.
        setDocVisible(false);
        setDocVisible(true);

        // Synchronously (pre-paint), the pane must be hidden — the
        // deferred scroll has NOT run yet (its rAFs are still queued).
        expect(pane.style.visibility).toBe("hidden");

        // Settle the deferred scroll → pane revealed.
        flushRaf();
        expect(pane.style.visibility).toBe("visible");
      } finally {
        rafSpy.mockRestore();
      }
    });
  });

  // BUGHUNT-2: input-event gate. Programmatic scroll without preceding
  // pointerdown/wheel/touchmove/keydown does NOT arm the settle timer →
  // setCursorIfAdvances is not called. The positive path (real input
  // arms the gate + cursor advances) is covered by e2e B3 because the
  // jsdom layout returns null for `lastFullyVisibleRowId` (no real
  // viewport) so a jsdom positive test would not exercise the POST
  // branch.
  //
  // #887 — the observation is now taken with the tab HIDDEN. Not a
  // convenience: jsdom's zero geometry makes every pane read as "at the
  // tail", so the read-at-the-tail arm fires on its own 500ms debounce and
  // would land a cursor write inside this test's wait window — a write that
  // has nothing to do with the input gate but is indistinguishable from one
  // at the mock. Hiding the tab closes THAT arm (its `isDocumentVisible`
  // gate) through production's own door and leaves the scroll-settle arm
  // fully armed, so what the assertion sees is the gate under test and
  // nothing else. The blur transition itself writes the cursor (the
  // browser-blur arm), hence the explicit clear before the scroll.
  describe("BUGHUNT-2 input-event gate", () => {
    it("scroll without preceding pointerdown does NOT call setCursorIfAdvances", async () => {
      // Seed enough rows for the scroll-settle path to be considered.
      const rows: ScrollbackMessage[] = Array.from({ length: 30 }, (_, i) => ({
        id: i + 1,
        network: "freenode",
        channel: "#grappa",
        server_time: i + 1,
        kind: "privmsg",
        sender: "alice",
        body: `row ${i + 1}`,
        meta: {},
      }));
      setScrollback({ "freenode #grappa": rows });

      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      expect(list).not.toBeNull();
      if (!list) throw new Error("scrollback DOM not found");

      // Close the #887 read-at-the-tail arm (visibility gate) and drop the
      // cursor write the blur transition itself performs.
      setDocVisible(false);
      await new Promise((r) => setTimeout(r, 0));
      mockSetCursorIfAdvances.mockClear();

      // Fire scroll without any prior pointerdown / wheel / touchmove /
      // keydown. The gate's `lastInputEventAtMs` stays null → settle
      // timer never arms.
      list.scrollTop = 100;
      list.dispatchEvent(new Event("scroll"));

      // Wait past the 500ms debounce + slop. Use real timers (this
      // suite doesn't enable fake timers).
      await new Promise((r) => setTimeout(r, 700));

      expect(mockSetCursorIfAdvances).not.toHaveBeenCalled();
    });
  });

  // #887 — read-at-the-tail. The arm that makes an UN-suppressed badge honest.
  //
  // Removing the focused-window suppression (selection.ts) left the badge with
  // no way DOWN while the operator sits at the tail of a quiet window: every
  // pre-existing writer fires when they stop looking (leave / blur / unmount)
  // or when they scroll (settle, gated on a real input event). A message
  // landing while they watch it land would have bumped the badge and left it
  // there — a stuck number instead of a vanishing one, the same complaint
  // wearing a different hat.
  //
  // So: tab visible + pane at the tail ⇒ what is rendered is being read.
  // jsdom's zero geometry reads as at-the-tail via `lastFullyVisibleRowId`'s
  // at-bottom short-circuit, which is exactly the state under test.
  describe("#887 read-at-the-tail cursor advance", () => {
    it("advances to the arriving row with NO operator input event", async () => {
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await waitFor(() => {
        expect(screen.getAllByTestId("scrollback-line")).toHaveLength(3);
      });

      // No pointerdown / wheel / touchmove / keydown, and no gesture: the
      // scroll-settle arm can never fire here. The only thing that can move
      // the cursor is the state "visible AND at the tail".
      await waitFor(
        () => {
          expect(mockSetCursorIfAdvances).toHaveBeenCalledWith("freenode", "#grappa", 3);
        },
        { timeout: 2_000 },
      );
    });

    it("stands down while the tab is hidden (a backgrounded tab is not being read)", async () => {
      seedReadCursor("freenode", "#grappa", 1);
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await waitFor(() => {
        expect(screen.getAllByTestId("scrollback-line")).toHaveLength(3);
      });

      // Hide, and drop the write the blur arm itself performs — what is under
      // test is whether the read-at-the-tail arm keeps firing afterwards.
      setDocVisible(false);
      await new Promise((r) => setTimeout(r, 0));
      mockSetCursorIfAdvances.mockClear();

      // Well past the debounce: a selected-but-backgrounded tab must keep
      // accruing its badge (the one property of the old suppression's
      // visibility gate worth keeping), so nothing may be marked read.
      await new Promise((r) => setTimeout(r, 900));
      expect(mockSetCursorIfAdvances).not.toHaveBeenCalled();
    });
  });

  // #981 — the pane PUBLISHES the same read-at-the-tail answer the cursor arm
  // above acts on, so `selection.ts` can suppress the badge for the window
  // being read without re-deriving (and eventually forking) the predicate.
  //
  // The geometric term is not bindable here — jsdom reports zero-height boxes,
  // so `atBottomNow` reads "at the tail" whatever the test does (measured
  // under #887: deleting that gate left every pane test green). What IS
  // bindable, and what these tests own, is everything around it: the tab
  // visibility term, the mount/unmount lifecycle, and the refusal to answer
  // for a window whose geometry has not been measured yet. The geometry
  // itself is an e2e.
  describe("#981 — the pane publishes which window it is reading at the tail", () => {
    it("publishes its own key while visible with rows rendered", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);

      await waitFor(() => expect(readingAtTailKey()).toBe("freenode #grappa"));
    });

    it("publishes nothing while the tab is hidden (a backgrounded tab is not being read)", async () => {
      setScrollback({ "freenode #grappa": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await waitFor(() => expect(readingAtTailKey()).toBe("freenode #grappa"));

      setDocVisible(false);

      await waitFor(() => expect(readingAtTailKey()).toBeNull());
    });

    it("publishes nothing for an EMPTY window (there is nothing on screen to read)", async () => {
      setScrollback({});
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await new Promise((r) => setTimeout(r, 50));

      expect(readingAtTailKey()).toBeNull();
    });

    it("clears on unmount — a pane that is gone is reading nothing", async () => {
      setScrollback({ "freenode #grappa": fixture });
      const { unmount } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      await waitFor(() => expect(readingAtTailKey()).toBe("freenode #grappa"));

      unmount();

      expect(readingAtTailKey()).toBeNull();
    });

    // The switch re-arms `atBottomNow` TRUE as an INTENT default before any
    // geometry is read (the 2026-06-01 scroll-contamination re-arm in the key
    // effect), and only the activation rAF×2 later replaces it with a real
    // measurement. Publishing across that gap would blink the ARRIVING
    // window's badge to 0 and back — the "vanishes on select" complaint #887
    // was filed about, in miniature. So the answer is withheld until the
    // arriving window's geometry has actually been measured.
    it("withholds the answer across a window switch until geometry is measured", async () => {
      const [chan, setChan] = createSignal("#a");
      setScrollback({ "freenode #a": fixture, "freenode #b": fixture });
      render(() => <ScrollbackPane networkSlug="freenode" channelName={chan()} kind="channel" />);
      // jsdom leaves scrollTo undefined; the switch's smooth-scroll interrupt
      // calls it (see the #608 W9 spec, same stub).
      (screen.getByTestId("scrollback") as HTMLDivElement).scrollTo = vi.fn();
      await waitFor(() => expect(readingAtTailKey()).toBe("freenode #a"));

      setChan("#b");

      // Synchronously after the switch: the arriving window is unmeasured.
      expect(readingAtTailKey()).toBeNull();
      // ...and once the activation has settled, it answers for the new window.
      await waitFor(() => expect(readingAtTailKey()).toBe("freenode #b"));
    });
  });

  // #230 — wheel-up loads older history even when the content UNDERFILLS
  // the container. When the loaded window is SHORTER than the viewport,
  // `.scrollback` is not natively scrollable (scrollHeight <= clientHeight),
  // so a mouse wheel produces NO native `scroll` event → `onScroll` never
  // fires → `loadMore` never triggers → the operator is stuck with no way
  // to page up into older scrollback. The fix reacts to the wheel event
  // itself: a wheel-UP (deltaY < 0) while at/near the top fires the SAME
  // `loadMore` the onScroll block uses. jsdom has no layout, so
  // scrollHeight == clientHeight == scrollTop == 0 — the exact underfill
  // geometry we need (not natively scrollable, scrollTop already at the
  // top). RED pre-fix: onWheel only stamped the input marker, loadMore
  // stayed uncalled. GREEN post-fix: the wheel-up path calls loadMore.
  describe("#230 — wheel-up triggers loadMore when content underfills", () => {
    it("wheel-UP on a non-overflowing pane calls loadMore", async () => {
      // A short buffer (few rows) — cic has loaded these but the server
      // may hold older history. In jsdom the pane never natively scrolls.
      const rows: ScrollbackMessage[] = Array.from({ length: 3 }, (_, i) => ({
        id: i + 1,
        network: "freenode",
        channel: "#grappa",
        server_time: i + 1,
        kind: "privmsg",
        sender: "alice",
        body: `row ${i + 1}`,
        meta: {},
      }));
      setScrollback({ "freenode #grappa": rows });

      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      expect(list).not.toBeNull();
      if (!list) throw new Error("scrollback DOM not found");

      // Sanity: the pane underfills (jsdom: all geometry is 0), so no
      // native scroll event can ever fire from a wheel. This is the trap.
      expect(list.scrollHeight).toBeLessThanOrEqual(list.clientHeight);

      // Wheel UP over the underfilled pane. onScroll never runs (nothing
      // scrolls); only the wheel path can rescue the operator.
      list.dispatchEvent(new WheelEvent("wheel", { deltaY: -120, bubbles: true }));

      await waitFor(() =>
        expect(loadMore).toHaveBeenCalledWith(
          "freenode",
          "#grappa",
          expect.any(Function),
          expect.any(Function),
        ),
      );
    });

    it("wheel-DOWN on a non-overflowing pane does NOT call loadMore", async () => {
      // Guard the direction gate: only wheel-UP pages older history.
      const rows: ScrollbackMessage[] = Array.from({ length: 3 }, (_, i) => ({
        id: i + 1,
        network: "freenode",
        channel: "#grappa",
        server_time: i + 1,
        kind: "privmsg",
        sender: "alice",
        body: `row ${i + 1}`,
        meta: {},
      }));
      setScrollback({ "freenode #grappa": rows });

      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      if (!list) throw new Error("scrollback DOM not found");

      list.dispatchEvent(new WheelEvent("wheel", { deltaY: 120, bubbles: true }));

      // Small settle window; loadMore must stay uncalled.
      await new Promise((r) => setTimeout(r, 100));
      expect(loadMore).not.toHaveBeenCalled();
    });

    it("wheel-UP on an OVERFLOWING pane does NOT call loadMore (onScroll owns that path)", async () => {
      // Review fix (#230): the wheel rescue must fire ONLY when the pane is
      // NOT natively scrollable (underfill). On an overflowing pane a
      // wheel-UP produces a native `scroll` event, so `onScroll` already
      // owns loadMore — with the CORRECT post-scroll geometry for the
      // scroll-position restore. If `onWheel` also fired loadMore, it would
      // run one tick EARLIER than the native scroll and capture a STALE
      // pre-scroll `scrollTop`; its post-fetch `.then` would then win the
      // in-flight race and restore to the wrong anchor, landing the viewport
      // ~wheel-delta px lower — partially undoing the operator's scroll. So
      // the wheel path must stay OUT when the pane can natively scroll.
      //
      // jsdom has no layout (all geometry reads 0), so we force the
      // overflowing shape via defineProperty: scrollHeight > clientHeight.
      const rows: ScrollbackMessage[] = Array.from({ length: 3 }, (_, i) => ({
        id: i + 1,
        network: "freenode",
        channel: "#grappa",
        server_time: i + 1,
        kind: "privmsg",
        sender: "alice",
        body: `row ${i + 1}`,
        meta: {},
      }));
      setScrollback({ "freenode #grappa": rows });

      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      if (!list) throw new Error("scrollback DOM not found");

      // Force the natively-scrollable shape: content taller than the
      // container, operator near (but not at) the top.
      Object.defineProperty(list, "scrollHeight", { value: 5000, configurable: true });
      Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 30, writable: true, configurable: true });

      list.dispatchEvent(new WheelEvent("wheel", { deltaY: -120, bubbles: true }));

      // Settle window; the wheel path must NOT fire loadMore — the native
      // `scroll` event (dispatched by the browser, not simulated here) is
      // what drives loadMore on an overflowing pane.
      await new Promise((r) => setTimeout(r, 100));
      expect(loadMore).not.toHaveBeenCalled();
    });
  });

  // #285 reopen (P0) — the FAIL-OPEN scroll gate. The first #285 fix (a
  // ResizeObserver) is necessary but NOT sufficient: on a cold iOS-PWA
  // kill+relaunch the boot read latches an INFLATED `--viewport-height`, the
  // container bakes to it, and NO subsequent box change ever fires — so the RO
  // never triggers, `measureOverflow` never re-runs, and the OLD default-deny
  // gate (`.scrollback { touch-action: none }`, only `.scrollback-overflowing`
  // → `pan-y`) leaves the pane PERMANENTLY dead. The reopen fix INVERTS the
  // gate to fail OPEN: base `.scrollback { touch-action: pan-y }`, and only
  // LOCK to `touch-action: none` (via a `.scrollback-locked` class bound to
  // the `scrollLocked` signal) when a TRUSTWORTHY measurement definitively
  // proves the content does not overflow. A false-positive pannable pane is
  // harmless; the P0 is the false-negative dead scroll — so an untrusted
  // (0 / unsettled) clientHeight NEVER locks. `shouldLockScrollGate` is the
  // pure decision seam (below); this describe pins the DOM wiring. CONSTRAINT:
  // the iOS touch-physics unlock itself is on-device-only
  // (feedback_playwright_webkit_not_ios_scroll) — this pins the WIRING.
  describe("#285 reopen — shouldLockScrollGate fail-open decision seam", () => {
    it("does NOT lock when content overflows a trusted viewport (pan-y needed)", () => {
      expect(shouldLockScrollGate({ scrollHeight: 5000, clientHeight: 500 })).toBe(false);
    });

    it("locks when content definitively fits a trusted (nonzero) clientHeight", () => {
      expect(shouldLockScrollGate({ scrollHeight: 100, clientHeight: 500 })).toBe(true);
    });

    it("locks when content exactly fills the viewport (not overflowing)", () => {
      expect(shouldLockScrollGate({ scrollHeight: 500, clientHeight: 500 })).toBe(true);
    });

    it("FAILS OPEN on an untrusted zero clientHeight (the cold-boot latch → never dead)", () => {
      // The reported P0: a pre-settle/unsettled measure reads clientHeight 0.
      // Under the OLD fail-CLOSED gate this latched the pane `touch-action:
      // none` forever. Fail-open MUST leave it pannable (no lock).
      expect(shouldLockScrollGate({ scrollHeight: 0, clientHeight: 0 })).toBe(false);
      expect(shouldLockScrollGate({ scrollHeight: 42, clientHeight: 0 })).toBe(false);
    });

    it("FAILS OPEN on a negative/NaN clientHeight (never trust a bad read)", () => {
      expect(shouldLockScrollGate({ scrollHeight: 10, clientHeight: -1 })).toBe(false);
      expect(shouldLockScrollGate({ scrollHeight: 10, clientHeight: Number.NaN })).toBe(false);
    });
  });

  // The DOM wiring of the fail-open gate: the `.scrollback-locked` class is
  // bound to the `scrollLocked` signal, recomputed by `measureOverflow` on the
  // mount + length + resize + ResizeObserver triggers. jsdom ships no
  // ResizeObserver and no layout, so we stub the observer + drive geometry via
  // defineProperty.
  describe("#285 reopen — fail-open gate DOM wiring", () => {
    const flushRaf = async (): Promise<void> => {
      await new Promise((r) =>
        requestAnimationFrame(() => requestAnimationFrame(() => r(undefined))),
      );
    };

    it("does NOT lock the pane at cold mount (jsdom clientHeight 0 → fail open, never dead)", async () => {
      // jsdom geometry is 0/0 → clientHeight is untrusted → the gate must NOT
      // lock. Under the OLD gate the DEFAULT was `touch-action: none` (dead);
      // the fail-open default carries NO `.scrollback-locked` class so the base
      // `pan-y` applies. This is the direct P0-protection wiring.
      setScrollback({ "freenode #grappa": fixture });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const pane = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      if (!pane) throw new Error("scrollback DOM not found");
      await flushRaf();
      expect(pane.classList.contains("scrollback-locked")).toBe(false);
    });

    it("recomputes the lock gate when the scroll container resizes (ResizeObserver)", async () => {
      let roCallback: ResizeObserverCallback | undefined;
      let observedEl: Element | undefined;
      class FakeResizeObserver {
        constructor(cb: ResizeObserverCallback) {
          roCallback = cb;
        }
        observe(el: Element): void {
          observedEl = el;
        }
        unobserve(): void {}
        disconnect(): void {}
      }
      vi.stubGlobal("ResizeObserver", FakeResizeObserver);
      try {
        setScrollback({ "freenode #grappa": fixture });
        const { container } = render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const pane = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
        if (!pane) throw new Error("scrollback DOM not found");

        // jsdom 0/0 → untrusted → fail open (not locked).
        await flushRaf();
        expect(pane.classList.contains("scrollback-locked")).toBe(false);

        // The observer MUST be wired onto the scroll container (hosts the gate).
        expect(observedEl).toBe(pane);

        // Settle to a TRUSTWORTHY geometry where content FITS (nonzero
        // clientHeight, scrollHeight <= clientHeight) — a box change with NO
        // window/visualViewport `resize` event. The gate must LOCK.
        Object.defineProperty(pane, "scrollHeight", { value: 100, configurable: true });
        Object.defineProperty(pane, "clientHeight", { value: 500, configurable: true });
        roCallback?.([], {} as ResizeObserver);
        await flushRaf();
        expect(pane.classList.contains("scrollback-locked")).toBe(true);

        // Content now overflows the same container → gate UNLOCKS (pan-y). Proves
        // the gate tracks geometry bidirectionally, not a one-shot latch.
        Object.defineProperty(pane, "scrollHeight", { value: 5000, configurable: true });
        Object.defineProperty(pane, "clientHeight", { value: 500, configurable: true });
        roCallback?.([], {} as ResizeObserver);
        await flushRaf();
        expect(pane.classList.contains("scrollback-locked")).toBe(false);
      } finally {
        vi.unstubAllGlobals();
      }
    });

    it("re-measures the gate on a post-mount settle timer, independent of any event", async () => {
      // #285 reopen part (3): the reported cold-boot settle fires NO resize /
      // box change, so a defensive event-independent re-measure on a short
      // post-mount timer is the belt-and-suspenders corrector. Stub RO to a
      // no-op so the ONLY corrective path is the timer.
      vi.useFakeTimers();
      class NoopResizeObserver {
        constructor(_cb: ResizeObserverCallback) {}
        observe(): void {}
        unobserve(): void {}
        disconnect(): void {}
      }
      vi.stubGlobal("ResizeObserver", NoopResizeObserver);
      try {
        setScrollback({ "freenode #grappa": fixture });
        const { container } = render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const pane = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
        if (!pane) throw new Error("scrollback DOM not found");

        // Flush the mount + length-effect measures against jsdom's 0/0 geometry
        // → untrusted → fail open (not locked). This settles the initial gate
        // BEFORE the viewport corrects, so the only remaining corrective path is
        // the settle timer (RO is a no-op, no resize is fired).
        await vi.advanceTimersByTimeAsync(50);
        expect(pane.classList.contains("scrollback-locked")).toBe(false);

        // Post-mount the viewport SETTLES: clientHeight is now a trustworthy
        // value against which content fits — but NO resize / RO / box change
        // fires (the reported no-event settle).
        Object.defineProperty(pane, "scrollHeight", { value: 100, configurable: true });
        Object.defineProperty(pane, "clientHeight", { value: 500, configurable: true });

        // Only the event-independent settle timer can correct the gate now.
        await vi.advanceTimersByTimeAsync(2000);
        expect(pane.classList.contains("scrollback-locked")).toBe(true);
      } finally {
        vi.unstubAllGlobals();
        vi.useRealTimers();
      }
    });

    it("disconnects the ResizeObserver on unmount (no leaked observer)", () => {
      const disconnect = vi.fn();
      class FakeResizeObserver {
        constructor(_cb: ResizeObserverCallback) {}
        observe(): void {}
        unobserve(): void {}
        disconnect = disconnect;
      }
      vi.stubGlobal("ResizeObserver", FakeResizeObserver);
      try {
        setScrollback({ "freenode #grappa": fixture });
        const { unmount } = render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        unmount();
        expect(disconnect).toHaveBeenCalled();
      } finally {
        vi.unstubAllGlobals();
      }
    });
  });

  // #778 — a container BOX change moves the fold, so a follower must be re-pinned
  // to the tail. The window/visualViewport `resize` arm already does this, but
  // chrome growing INSIDE the shell (the compose-box send-error line, a wrapping
  // composer) shrinks this box with NO resize event: measured on the #580 e2e, a
  // 25px `.compose-box-error` mounting after the tail write left the pane 32px
  // short of the tail with the just-sent row clipped under it.
  describe("#778 — a container box change re-pins a follower to the tail", () => {
    const flushRaf = async (): Promise<void> => {
      await new Promise((r) =>
        requestAnimationFrame(() => requestAnimationFrame(() => r(undefined))),
      );
    };

    const renderWithFakeRO = async (): Promise<{
      pane: HTMLDivElement;
      fire: () => void;
      scrollIntoViewSpy: ReturnType<typeof vi.fn>;
    }> => {
      let roCallback: ResizeObserverCallback | undefined;
      class FakeResizeObserver {
        constructor(cb: ResizeObserverCallback) {
          roCallback = cb;
        }
        observe(): void {}
        unobserve(): void {}
        disconnect(): void {}
      }
      vi.stubGlobal("ResizeObserver", FakeResizeObserver);
      const scrollIntoViewSpy = vi.fn();
      // biome-ignore lint/suspicious/noExplicitAny: jsdom Element type compat
      (Element.prototype as any).scrollIntoView = scrollIntoViewSpy;
      setScrollback({ "freenode #grappa": fixture });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const pane = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      if (!pane) throw new Error("scrollback DOM not found");
      // No read cursor → no divider → the cold-mount activation tails and arms
      // followMode from the (jsdom 0/0 ⇒ at-bottom) geometry.
      await flushRaf();
      scrollIntoViewSpy.mockClear();
      return { pane, fire: () => roCallback?.([], {} as ResizeObserver), scrollIntoViewSpy };
    };

    it("re-pins the tail when the container SHRINKS under a follower", async () => {
      try {
        const { pane, fire, scrollIntoViewSpy } = await renderWithFakeRO();
        // The shell chrome grew below the pane: same content, shorter box.
        Object.defineProperty(pane, "scrollHeight", { value: 1650, configurable: true });
        Object.defineProperty(pane, "clientHeight", { value: 187, configurable: true });
        fire();
        await flushRaf();
        expect(scrollIntoViewSpy).toHaveBeenCalledWith({ block: "end" });
      } finally {
        vi.unstubAllGlobals();
      }
    });

    it("does NOT scroll when the box did not change (the observe() baseline callback)", async () => {
      try {
        const { fire, scrollIntoViewSpy } = await renderWithFakeRO();
        // ResizeObserver delivers a callback on observe() with the CURRENT size;
        // a width-only change fires one too. Neither moved the fold, and
        // tail-snapping on them would fight the cold-mount marker activation.
        fire();
        await flushRaf();
        expect(scrollIntoViewSpy).not.toHaveBeenCalled();
      } finally {
        vi.unstubAllGlobals();
      }
    });
  });

  // #230 (mobile) — the pure underfill-rescue DECISION seam. Both the desktop
  // wheel path and the mobile touch path funnel through this one function
  // (implement-once); it is the CORE proof because Playwright's webkit project
  // does NOT reproduce real iOS scroll physics, so the mobile bug lives or dies
  // on this decision, not on an e2e. `revealOlderIntent` is the normalized
  // "operator wants older history" signal: wheel deltaY < 0 (desktop) OR a
  // touch finger-drag DOWN the screen (mobile). The `!nativelyScrollable` guard
  // keeps the rescue OUT of the overflowing case, where onScroll owns loadMore
  // with the correct post-scroll geometry.
  describe("#230 — shouldRescueUnderfillLoadOlder decision seam", () => {
    it("underfilled pane + reveal-older intent near the top → true", () => {
      expect(
        shouldRescueUnderfillLoadOlder({
          scrollHeight: 400,
          clientHeight: 800,
          scrollTop: 0,
          revealOlderIntent: true,
          thresholdPx: 200,
        }),
      ).toBe(true);
    });

    it("OVERFLOWING pane + reveal-older intent → false (onScroll owns it)", () => {
      expect(
        shouldRescueUnderfillLoadOlder({
          scrollHeight: 5000,
          clientHeight: 500,
          scrollTop: 0,
          revealOlderIntent: true,
          thresholdPx: 200,
        }),
      ).toBe(false);
    });

    it("underfilled pane but scrollTop past the top threshold → false", () => {
      expect(
        shouldRescueUnderfillLoadOlder({
          scrollHeight: 400,
          clientHeight: 800,
          scrollTop: 250,
          revealOlderIntent: true,
          thresholdPx: 200,
        }),
      ).toBe(false);
    });

    it("underfilled pane + NO reveal-older intent (wrong drag direction) → false", () => {
      expect(
        shouldRescueUnderfillLoadOlder({
          scrollHeight: 400,
          clientHeight: 800,
          scrollTop: 0,
          revealOlderIntent: false,
          thresholdPx: 200,
        }),
      ).toBe(false);
    });
  });

  // #230 (mobile) — the touch path wiring. On iOS an underfilled `.scrollback`
  // (touch-action: none, non-overflowing) emits NO native `scroll` on a touch
  // drag, so `onScroll` never fires and the desktop wheel rescue has no touch
  // counterpart. A finger drag DOWN the screen (clientY increases → dy > 0)
  // reveals content ABOVE = older history — the touch analogue of wheel
  // deltaY < 0 — and must funnel into the SAME `maybeLoadOlder` the wheel path
  // uses. jsdom has no real TouchEvent/Touch, so these dispatch a synthetic
  // touch* Event with a hand-attached `touches` list to exercise the
  // element-level {passive:false} listener bound in onMount. This proves the
  // WIRING (gesture → decision → loadMore); the on-device iOS physics can only
  // be confirmed by a real-device dogfood (see the spec header).
  describe("#230 — touch-drag-down triggers loadMore when content underfills", () => {
    const shortRows = (): ScrollbackMessage[] =>
      Array.from({ length: 3 }, (_, i) => ({
        id: i + 1,
        network: "freenode",
        channel: "#grappa",
        server_time: i + 1,
        kind: "privmsg",
        sender: "alice",
        body: `row ${i + 1}`,
        meta: {},
      }));

    const fireTouch = (el: HTMLElement, type: string, ...clientYs: number[]): void => {
      const ev = new Event(type, { bubbles: true, cancelable: true });
      Object.defineProperty(ev, "touches", {
        value: clientYs.map((clientY) => ({ clientY })),
        configurable: true,
      });
      const changed = clientYs.map((clientY, identifier) => ({ clientY, identifier }));
      Object.defineProperty(ev, "changedTouches", { value: changed });
      el.dispatchEvent(ev);
    };

    it("finger drag DOWN on an underfilled pane calls loadMore", async () => {
      setScrollback({ "freenode #grappa": shortRows() });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      if (!list) throw new Error("scrollback DOM not found");

      // Underfill precondition (jsdom: all geometry is 0 → not natively
      // scrollable, scrollTop already at the top).
      expect(list.scrollHeight).toBeLessThanOrEqual(list.clientHeight);

      // Finger starts high, drags DOWN the screen (clientY 100 → 260): dy > 0
      // = reveal older. Only the touch path can rescue an underfilled pane.
      fireTouch(list, "touchstart", 100);
      fireTouch(list, "touchmove", 260);

      await waitFor(() =>
        expect(loadMore).toHaveBeenCalledWith(
          "freenode",
          "#grappa",
          expect.any(Function),
          expect.any(Function),
        ),
      );
    });

    it("finger drag UP on an underfilled pane does NOT call loadMore", async () => {
      setScrollback({ "freenode #grappa": shortRows() });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      if (!list) throw new Error("scrollback DOM not found");

      // Finger drags UP (clientY 260 → 100): dy < 0 = reveal newer, not older.
      fireTouch(list, "touchstart", 260);
      fireTouch(list, "touchmove", 100);

      await new Promise((r) => setTimeout(r, 100));
      expect(loadMore).not.toHaveBeenCalled();
    });

    it("finger drag DOWN on an OVERFLOWING pane does NOT call loadMore (onScroll owns it)", async () => {
      setScrollback({ "freenode #grappa": shortRows() });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      if (!list) throw new Error("scrollback DOM not found");

      // Force the natively-scrollable shape (content taller than the container).
      // A touch drag then produces a native `scroll`, so onScroll owns loadMore
      // with the correct post-scroll geometry — the touch rescue must stay out.
      Object.defineProperty(list, "scrollHeight", { value: 5000, configurable: true });
      Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 30, writable: true, configurable: true });

      fireTouch(list, "touchstart", 100);
      fireTouch(list, "touchmove", 260);

      await new Promise((r) => setTimeout(r, 100));
      expect(loadMore).not.toHaveBeenCalled();
    });

    it("two-finger (pinch) touchmove on an underfilled pane does NOT call loadMore", async () => {
      // The rescue is a SINGLE-finger page-up gesture; a two-finger pinch is not
      // a load-older intent even if the first finger drifts downward.
      setScrollback({ "freenode #grappa": shortRows() });
      const { container } = render(() => (
        <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
      ));
      const list = container.querySelector('[data-testid="scrollback"]') as HTMLDivElement | null;
      if (!list) throw new Error("scrollback DOM not found");

      // Two active touches, both moving DOWN — a pinch/multi-touch, not a drag.
      fireTouch(list, "touchstart", 100, 300);
      fireTouch(list, "touchmove", 260, 460);

      await new Promise((r) => setTimeout(r, 100));
      expect(loadMore).not.toHaveBeenCalled();
    });
  });

  // freeze the pane's scroll for its whole lifetime. #219 gated the freeze
  // on the media-viewer snapshot only; the generalization keys it on the
  // shared overlay refcount (`overlayScrollLock.overlayCount()`), which
  // every covering modal/drawer already pushes into (the media viewer is
  // just one participant). A resize while an overlay is open — the exact
  // authority a mobile fullscreen modal fires via visualViewport — must
  // NOT snap the pane to the tail.
  //
  // jsdom has no layout, so we assert via the tail `scrollIntoView` the
  // resize→scrollToActivation("tail-only") path calls when NOT frozen.
  // Pre-fix (media-only gate) a plain overlay push does not freeze → the
  // tail scrollIntoView fires. Post-fix it is suppressed while the
  // refcount is non-zero, and resumes once the overlay closes.
  describe("#219-general — covering overlay freezes the pane (any overlay, not just media)", () => {
    let scrollIntoViewSpy: ReturnType<typeof vi.fn>;

    beforeEach(() => {
      resetOverlayLock();
      scrollIntoViewSpy = vi.fn();
      // biome-ignore lint/suspicious/noExplicitAny: jsdom Element type compat
      (Element.prototype as any).scrollIntoView = scrollIntoViewSpy;
    });

    afterEach(() => {
      resetOverlayLock();
    });

    const seedRows = (): void => {
      setScrollback({
        "freenode #grappa": Array.from({ length: 20 }, (_, i) => ({
          id: i + 1,
          network: "freenode",
          channel: "#grappa",
          server_time: i + 1,
          kind: "privmsg" as const,
          sender: "alice",
          body: `row ${i + 1}`,
          meta: {},
        })),
      });
    };

    // rAF drain — scrollToActivation schedules the tail scrollIntoView
    // inside a double-rAF (geometry-after-layout idiom).
    const flushRaf = async (): Promise<void> => {
      await new Promise((r) =>
        requestAnimationFrame(() => requestAnimationFrame(() => r(undefined))),
      );
    };

    it("a resize with NO overlay open snaps to the tail (baseline — the authority fires)", async () => {
      seedRows();
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await flushRaf();
      scrollIntoViewSpy.mockClear();

      window.dispatchEvent(new Event("resize"));
      await flushRaf();

      // No overlay → not frozen → the tail-snap authority scrolls.
      expect(scrollIntoViewSpy).toHaveBeenCalled();
    });

    it("a resize WHILE a covering overlay is open does NOT snap to the tail (frozen)", async () => {
      seedRows();
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await flushRaf();

      // Open a covering overlay via the shared refcount (any modal does
      // this — Confirm/Names/Who/Archive/DeleteAccount/TopicBar). No media
      // viewer involved: this is the case #219's media-only gate missed.
      pushOverlay(null);
      await flushRaf();
      scrollIntoViewSpy.mockClear();

      window.dispatchEvent(new Event("resize"));
      await flushRaf();

      // Covered pane is frozen → the tail-snap authority is gated out.
      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
    });

    it("after the overlay closes, the pane resumes normal activation (thaw)", async () => {
      seedRows();
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await flushRaf();

      pushOverlay(null);
      await flushRaf();
      popOverlay(null);
      await flushRaf();
      scrollIntoViewSpy.mockClear();

      window.dispatchEvent(new Event("resize"));
      await flushRaf();

      // Overlay gone → freeze lifted → the authority scrolls again.
      expect(scrollIntoViewSpy).toHaveBeenCalled();
    });

    // #608 step 2 — the freeze is DERIVED from the live overlay refcount, not a
    // separately-cleared latch. The thaw must follow the count→0 edge the same
    // tick it happens, independent of whether the deferred snapshot-clear rAF
    // has run. Pre-fix (`isOverlayFrozen` = `overlayScrollSnapshot !== null`)
    // the pane stayed frozen until the clear rAF fired — and a leaked / never-
    // firing clear stranded it FOREVER (the field bug root). Post-fix
    // `isOverlayFrozen` = `overlayCount() > 0`, so a resize snaps to the tail
    // the instant the last overlay closes, with no reliance on the clear.
    it("thaws the instant count→0, without awaiting the deferred snapshot clear (live-derived freeze)", async () => {
      seedRows();
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await flushRaf();

      pushOverlay(null);
      await flushRaf();

      // Close the last overlay, then IMMEDIATELY resize — NO flushRaf between,
      // so the deferred snapshot-clear rAF has NOT run. The live-derived freeze
      // must already read false because `overlayCount() === 0`.
      popOverlay(null);
      scrollIntoViewSpy.mockClear();

      window.dispatchEvent(new Event("resize"));
      await flushRaf();

      expect(scrollIntoViewSpy).toHaveBeenCalled();
    });

    // #608 step 3 (characterization for the applier funnel) — a message
    // arriving WHILE a covering overlay is up must NOT tail-follow the covered
    // pane: the length-effect re-asserts the held snapshot (a `scrollTop`
    // write), it never tails (`scrollIntoView`). This pins the
    // overlay-freeze ▸ tail-follow precedence AT the length-effect — the exact
    // branch order about to be routed through the pure `resolveIntent` core. The
    // e2e twin is issue196-preview-scroll-live-arrival; this is the
    // jsdom-observable half (the scrollIntoView spy).
    it("a message arriving while an overlay is up does NOT tail-follow the covered pane (frozen)", async () => {
      seedRows();
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await flushRaf();

      pushOverlay(null);
      await flushRaf();
      scrollIntoViewSpy.mockClear();

      // A new message lands (rows length 20 → 21) → the length-effect runs.
      setScrollback({
        "freenode #grappa": Array.from({ length: 21 }, (_, i) => ({
          id: i + 1,
          network: "freenode",
          channel: "#grappa",
          server_time: i + 1,
          kind: "privmsg" as const,
          sender: "alice",
          body: `row ${i + 1}`,
          meta: {},
        })),
      });
      await flushRaf();

      // Frozen → the length-effect re-asserts the snapshot; it does not tail.
      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
    });

    // #608 step 3 (characterization for the applier funnel) — the W1 overlay
    // RESTORE write. When a covering overlay opens the pane's scrollTop is
    // captured; if the ref-keyed <For> then resets it to 0 under the overlay (a
    // message arriving beneath a modal), the overlay effect re-asserts the
    // captured px across rAF×2. This pins that restore write observably BEFORE
    // the applier extracts it into its own `applyOverlayRestore` entrypoint (W1
    // restores on BOTH refcount edges, so it can't reuse the commit-frame
    // overlay-freeze dispatch which requires `isOverlayFrozen()`). scrollIntoView
    // is spied no-op by the block's beforeEach, so the mount tail-follow can't
    // overwrite the restore.
    it("re-asserts the captured scrollTop across the overlay edge (the W1 restore)", async () => {
      seedRows();
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      await flushRaf();

      // Reader parked at 250px.
      Object.defineProperty(list, "scrollTop", { value: 250, writable: true, configurable: true });

      // Overlay opens → the effect captures scrollTop (250) on the open edge.
      pushOverlay(null);
      // The ref-keyed <For> resets scrollTop to 0 under the overlay.
      list.scrollTop = 0;
      await flushRaf();

      // The overlay restore re-asserts the captured 250 (same key).
      expect(list.scrollTop).toBe(250);
    });

    // Regression (review PLAUSIBLE): a rapid close→reopen of a covering
    // overlay (refcount 1→0→1) — one modal closing as another opens in the
    // same tick, e.g. /names dismissed by a nick-click that opens a query
    // that itself surfaces a modal — must NOT leave the pane thawed while an
    // overlay is still up. The close transition's snapshot-clear must not
    // null the snapshot the reopen transition just re-armed. After the
    // dust settles with the refcount back at 1, a resize must still be frozen.
    it("a rapid close→reopen (refcount 1→0→1) keeps the pane frozen (snapshot not stale-cleared)", async () => {
      seedRows();
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      await flushRaf();

      // First overlay up.
      pushOverlay(null);
      await flushRaf();

      // Close then immediately reopen — the two transitions' effects + rAFs
      // interleave. Refcount ends at 1 (an overlay IS open).
      popOverlay(null);
      pushOverlay(null);
      await flushRaf();
      await flushRaf();
      scrollIntoViewSpy.mockClear();

      // An overlay is still open → the pane must be frozen.
      window.dispatchEvent(new Event("resize"));
      await flushRaf();

      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
    });

    // #608 (regression, media-viewer close snap) — the freeze holds the reader's
    // position for the overlay's whole lifetime, but the follow INTENT could be
    // left stale. When the reader is scrolled up (snapshot mid-list) but
    // `followMode` is still true — the scroll-up onScroll edge dropped by the
    // freeze bail (a scroll racing the freeze engaging) — the close edge restores
    // the mid position AND a lingering `tailFollowWhenSettled` poll (which gates
    // only on `followMode`/`isConnected`, not the freeze) fail-safe-tailed the
    // pane the instant the overlay closed: the reader was yanked to the bottom on
    // close (the #219 media-viewer report, e2e issue219-overlay-scroll-hold). The
    // fix reconciles `followMode` with the RESTORED geometry on the overlay edges
    // (the snapshot is the reader's trusted position): mid-list snapshot ⇒
    // `followMode=false`, so a later content-change never tails. Derived from
    // geometry — no separately-cleared latch. The e2e twin drives the real resize
    // authority; this is the jsdom-observable half (the scrollIntoView spy).
    it("reconciles followMode to a mid-list snapshot on overlay close (a later resize does NOT snap)", async () => {
      seedRows();
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const list = screen.getByTestId("scrollback") as HTMLDivElement;
      await flushRaf();

      // A tall, genuinely-scrollable pane with the reader parked mid-list. No
      // scroll event is dispatched, so `followMode` stays at its stale mount value
      // (true) — the exact stuck-follow state the freeze/onScroll race produces
      // (the scroll-up onScroll edge dropped by the freeze bail). This is the
      // inverse of the thaw case above (whose snapshot sits at the tail → the
      // resize legitimately re-pins): here the reader is mid-list, so the follow
      // intent must be reconciled OFF and the resize must be a no-op.
      Object.defineProperty(list, "scrollHeight", { value: 2000, configurable: true });
      Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
      Object.defineProperty(list, "scrollTop", { value: 750, writable: true, configurable: true });

      // Overlay opens at the mid position (snapshot=750) then closes.
      pushOverlay(null);
      await flushRaf();
      popOverlay(null);
      await flushRaf();
      scrollIntoViewSpy.mockClear();

      // A resize fires after the close (the e2e's real authority). Reader was
      // mid-list → followMode reconciled false → onResize's follow gate is off →
      // no tail snap. Pre-fix followMode was stale-true → the resize snapped.
      window.dispatchEvent(new Event("resize"));
      await flushRaf();

      expect(scrollIntoViewSpy).not.toHaveBeenCalled();
    });

    // #1121 — the close edge must answer TWO questions, and they live in TWO
    // DIFFERENT epochs:
    //
    //   * the follow INTENT — "was the reader following when the freeze began?"
    //     — is a fact about the OPEN edge;
    //   * the GEOMETRY (`atBottomNow`) — "is the pane at the tail right now?" —
    //     is a fact about the CLOSE edge.
    //
    // `applyOverlayRestore` computed ONE number for both and spent it on the
    // intent alone: `scrollHeight` read NOW minus `target` captured on the OPEN
    // edge. Content arriving under the overlay grows `scrollHeight` by Δ, so for
    // a reader who was sitting exactly AT the tail that number reads Δ — "the
    // reader is Δ above the tail" — and `followMode` was reconciled OFF for
    // someone who never moved. The geometry was not republished at all: the pane
    // never moved while frozen, so `scrollTop === target`, the restore's no-op
    // early-return fires, no `scroll` event is emitted, and `atBottomNow` stays
    // stale-TRUE.
    //
    // Two signals, three field symptoms (the reporter's, testnet, 3 runs): the
    // dead intent hides every message arriving after the close, and the stale
    // geometry hides BOTH rescue affordances — the floating button is
    // `<Show when={!atBottomNow()}>`, and `readingAtTailKey` (published from the
    // same `atBottomNow`) is what `selection.ts` uses to SUPPRESS the unread
    // badge. The button and the badge are ONE signal with two consumers by
    // design (see `readingAtTail`), which is why two mutants — not three — cover
    // this block.
    //
    // Same site as the #608 reconciliation above and it must not undo it: a
    // mid-list snapshot still reconciles the intent OFF. The distinction is the
    // EPOCH the distance is measured in, not the presence of the reconciliation.
    describe("#1121 — closing an overlay over a tail reader must not strand them", () => {
      // The field scenario: a reader MEASURED at the tail, an overlay opened
      // over them, three lines arriving underneath (rows land AND the extent
      // grows while the freeze holds scrollTop), then the close.
      //
      // The scroll event before the overlay is load-bearing, not decoration: it
      // is what sets `tailGeometryMeasured`. Without it `readingAtTailKey`
      // withholds its answer and publishes `null` regardless, so the badge
      // assertion below would pass on the unfixed code — a vacuous test.
      const strandATailReader = async (): Promise<HTMLDivElement> => {
        seedRows();
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const list = screen.getByTestId("scrollback") as HTMLDivElement;
        await flushRaf();

        Object.defineProperty(list, "scrollHeight", { value: 2000, configurable: true });
        Object.defineProperty(list, "clientHeight", { value: 500, configurable: true });
        Object.defineProperty(list, "scrollTop", {
          value: 1500,
          writable: true,
          configurable: true,
        });
        // distance = 2000 - 1500 - 500 = 0 → at the tail, and MEASURED.
        list.dispatchEvent(new Event("scroll"));
        await flushRaf();

        pushOverlay(null);
        await flushRaf();

        // Three lines land underneath. 400px of growth — the reporter's three
        // chat lines are already well past the 50px threshold.
        Object.defineProperty(list, "scrollHeight", { value: 2400, configurable: true });
        setScrollback({
          "freenode #grappa": Array.from({ length: 23 }, (_, i) => ({
            id: i + 1,
            network: "freenode",
            channel: "#grappa",
            server_time: i + 1,
            kind: "privmsg" as const,
            sender: "alice",
            body: `row ${i + 1}`,
            meta: {},
          })),
        });
        await flushRaf();

        popOverlay(null);
        await flushRaf();
        return list;
      };

      it("keeps the follow intent alive, so a message arriving after the close is tailed", async () => {
        const list = await strandATailReader();
        scrollIntoViewSpy.mockClear();

        // A fourth line arrives with no overlay in the way. A reader who was
        // following must be tailed onto it. Pre-fix `followMode` was reconciled
        // false by the mixed-epoch read, so the length-effect never armed
        // tail-follow and the line stayed below the fold indefinitely — the
        // reporter's "continuo a non vedere un cazzo".
        Object.defineProperty(list, "scrollHeight", { value: 2500, configurable: true });
        setScrollback({
          "freenode #grappa": Array.from({ length: 24 }, (_, i) => ({
            id: i + 1,
            network: "freenode",
            channel: "#grappa",
            server_time: i + 1,
            kind: "privmsg" as const,
            sender: "alice",
            body: `row ${i + 1}`,
            meta: {},
          })),
        });
        // The tail-follow settle poll is frame-budgeted (SETTLE_MAX_FRAMES = 30)
        // and jsdom never lays out, so `isSettled` can never hold: the write
        // arrives on the fail-safe frame. Drain past the budget.
        for (let i = 0; i < 20; i++) await flushRaf();

        expect(scrollIntoViewSpy).toHaveBeenCalled();
      });

      it("republishes the geometry, so the floating scroll-to-bottom button appears", async () => {
        await strandATailReader();

        // The pane is parked 400px above the tail. Pre-fix the restore wrote
        // nothing (position already held), no scroll event fired, `atBottomNow`
        // stayed stale-true and the button stayed unmounted — the reporter's
        // "non c'e' nessun bottone di scroll".
        expect(screen.queryByTestId("scroll-to-bottom")).not.toBeNull();
      });

      it("stops claiming the reader is at the tail, so the unread badge is not suppressed", async () => {
        await strandATailReader();

        // Same stale `atBottomNow`, second consumer: the pane publishes
        // `readingAtTailKey`, and `selection.ts` suppresses this window's unread
        // count while it names it. Parked above the tail, the honest answer is
        // `null` — every unknown collapses to "show the badge".
        expect(readingAtTailKey()).toBeNull();
      });
    });

    // #1701 — the CONTAINER axis of the defect #1121 closed on the CONTENT axis,
    // at the same site and for the same reason: the freeze holds ONE number, a
    // scrollTop, and a scrollTop only names the position it was captured at
    // while the box it was measured in is the same box. #1121's box was steady
    // and the CONTENT grew under it; here the content is steady and the BOX
    // shortens.
    //
    // The field path is the docked audio player. It is tuned from the rail's
    // station picker, the picker is a `createOverlayLock` surface, and picking
    // deliberately does NOT close it (RailRadio: "Auditioning stations is the
    // second kind, so the picker stays up") — so the bar mounts between
    // `.scrollback-pane` and `.compose-box` WHILE the freeze is up. The #778
    // ResizeObserver re-pin that exists for exactly this class ("chrome growing
    // inside the shell shrinks THIS box with no event at all") is gated out by
    // `isOverlayFrozen()`, correctly — a mid-list reader under an overlay must
    // not be yanked — and no overlay edge fires again until the close. So the
    // restore replays a px that is short of the tail by the bar's height and the
    // reader is left looking at a pane whose last lines sit below the fold: the
    // reported "opening the player does not push the scrollback up".
    //
    // The cure is derived from the CAPTURED clientHeight, not from the observer,
    // so it holds whether or not the RO fired — which matters, because the field
    // report does not say which of the two suppressed paths ran and this test
    // cannot settle that either.
    describe("#1701 — chrome mounting under an overlay strands a tail reader", () => {
      // `.audio-mini-player`: a 2.5rem control (35px at this app's 14px root)
      // plus 0.4rem block padding either side and a 1px top border.
      const BAR_PX = 47;
      const VIEWPORT_PX = 500;
      const EXTENT_PX = 2000;

      afterEach(() => {
        vi.unstubAllGlobals();
      });

      const mountChromeUnderOverlay = async (scrollTop: number): Promise<HTMLDivElement> => {
        let roCallback: ResizeObserverCallback | undefined;
        class FakeResizeObserver {
          constructor(cb: ResizeObserverCallback) {
            roCallback = cb;
          }
          observe(): void {}
          unobserve(): void {}
          disconnect(): void {}
        }
        vi.stubGlobal("ResizeObserver", FakeResizeObserver);

        seedRows();
        render(() => (
          <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
        ));
        const list = screen.getByTestId("scrollback") as HTMLDivElement;
        await flushRaf();

        Object.defineProperty(list, "scrollHeight", { value: EXTENT_PX, configurable: true });
        Object.defineProperty(list, "clientHeight", { value: VIEWPORT_PX, configurable: true });
        Object.defineProperty(list, "scrollTop", {
          value: scrollTop,
          writable: true,
          configurable: true,
        });
        // MEASURED, not merely set — same load-bearing scroll event as #1121's
        // helper: without it `tailGeometryMeasured` is unset and the geometry the
        // restore republishes is withheld.
        list.dispatchEvent(new Event("scroll"));
        await flushRaf();

        pushOverlay(null);
        await flushRaf();
        scrollIntoViewSpy.mockClear();

        // The bar takes its space. The scroll list loses height; the CONTENT is
        // untouched, which is what separates this from #1121.
        Object.defineProperty(list, "clientHeight", {
          value: VIEWPORT_PX - BAR_PX,
          configurable: true,
        });
        roCallback?.([], {} as ResizeObserver);
        await flushRaf();

        return list;
      };

      it("drops the #778 re-pin while the overlay is up (the freeze eats it, as designed)", async () => {
        const list = await mountChromeUnderOverlay(EXTENT_PX - VIEWPORT_PX);

        // Characterization, not a defect: the freeze outranking the re-pin is
        // what keeps a mid-list reader still. It is the CLOSE edge that owes the
        // tail reader an honest answer, and the test below is where that is due.
        expect(scrollIntoViewSpy).not.toHaveBeenCalled();
        expect(list.scrollTop).toBe(EXTENT_PX - VIEWPORT_PX);
      });

      it("lands a tail reader ON the tail when the overlay closes, not on the stale px", async () => {
        const list = await mountChromeUnderOverlay(EXTENT_PX - VIEWPORT_PX);

        popOverlay(null);
        await flushRaf();

        // The tail of a 2000px buffer seen through a 453px box is 1547 — not the
        // 1500 that was the tail of the 500px box the snapshot was taken in.
        // Pre-fix the restore replayed 1500 and the last 47px, two chat lines,
        // stayed under the bar for as long as the reader kept reading.
        expect(list.scrollTop).toBe(EXTENT_PX - (VIEWPORT_PX - BAR_PX));
      });

      it("still holds a MID-LIST reader across the same shrink (the #608 posture is not widened)", async () => {
        const list = await mountChromeUnderOverlay(750);

        popOverlay(null);
        await flushRaf();

        // distance 2000-750-500 = 750, far past the tail band: this reader asked
        // for a position, not for the tail, and a shorter box does not change
        // what they asked for. Guards the fix against becoming "always tail".
        expect(list.scrollTop).toBe(750);
      });
    });
  });

  // affordances. Rendered as flex siblings BEFORE `.scrollback` they
  // shrink the scroll list when they mount, shifting the reader's anchor
  // and losing their place in the channel buffer. The fix moves the whole
  // family into a dedicated overlay layer that floats above the scroll
  // list instead of sharing its flow. This pins the structural contract:
  // the card lives in the overlay, the scroll list does NOT.
  describe("#133 top-pinned cards float in an overlay, not the scroll flow", () => {
    const overlayBundle: WhoisBundle = {
      network: "overlaynet",
      target: "carol",
      source: "user",
      user: "carol_u",
      host: "carol.host",
      realname: "Carol",
      server: "irc.overlaynet",
      server_info: "Overlay Hub",
      is_operator: false,
      oper_text: null,
      idle_seconds: null,
      signon: null,
      channels: null,
      using_ssl: false,
      is_registered: false,
      is_admin: false,
      is_services_admin: false,
      is_helper: false,
      is_chanop: false,
      is_agent: false,
      is_java: false,
      umodes: null,
      away_message: null,
      actually_host: null,
      actually_ip: null,
      account: null,
      secure: false,
      secure_cipher: null,
      certfp: null,
      extra_lines: null,
      avatar_url: null,
      grappa_client_ips: null,
      grappa_client_last_known_ip: null,
    };

    afterEach(() => {
      dismissWhoisCard("overlaynet");
      setPeekRows({});
    });

    it("mounts the WHOIS card inside the overlay layer, separate from the scroll list", () => {
      setWhoisBundle("overlaynet", overlayBundle);
      render(() => <ScrollbackPane networkSlug="overlaynet" channelName="#x" kind="channel" />);

      const overlay = screen.getByTestId("scrollback-overlay");
      const card = screen.getByTestId("whois-card");
      const list = screen.getByTestId("scrollback");

      // The card floats in the overlay layer...
      expect(overlay).toContainElement(card);
      // ...and the overlay must NOT wrap the scroll list — that separation
      // is what keeps the reader's scroll position stable when a card mounts.
      expect(overlay).not.toContainElement(list);
    });

    // issue 2625 — the `$server` peek card is one of these cards, and for it
    // the separation is load-bearing twice: every `.scrollback-line` query the
    // pane makes (the reading anchor, the anchored top, the gestures'
    // `closest()`) runs on the scroll list, so a card drawn INSIDE it would put
    // its `$server` rows among the window's own lines.
    it("mounts the $server peek card inside the overlay layer, outside the scroll list", () => {
      setPeekRows({
        overlaynet: [
          {
            id: 9001,
            network: "overlaynet",
            channel: "$server",
            server_time: 0,
            kind: "notice",
            sender: "NickServ",
            body: "Nickname carol is registered",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="overlaynet" channelName="#x" kind="channel" />);

      const overlay = screen.getByTestId("scrollback-overlay");
      const card = screen.getByTestId("server-peek");
      const list = screen.getByTestId("scrollback");

      expect(overlay).toContainElement(card);
      expect(list).not.toContainElement(card);
    });
  });

  // #222 — presence-filter WIRING through rows(). The pure precedence math
  // (49 shown / 50 hidden + the truth table) is proven in
  // presenceFilter.test.ts; THIS block proves ScrollbackPane's rows() memo
  // actually feeds the LIVE membersByChannel() count into the filter (the
  // review-flagged hole: a hard-coded `channelPresenceVisible(key(), 0)`
  // would pass every pure test yet silently break auto-hide). The e2e can't
  // cover this — 50 real peers from one IP risks bahamut autokill — so the
  // component test seeding members past the threshold is the authoritative
  // size-default-wiring witness.
  describe("#222 presence filter — rows() size-default wiring", () => {
    // one privmsg + one join for #pf on network n. The join is the
    // suppressible row; the privmsg is the survivor.
    const pfFixture: ScrollbackMessage[] = [
      {
        id: 1,
        network: "n",
        channel: "#pf",
        server_time: 1,
        kind: "privmsg",
        sender: "alice",
        body: "real content",
        meta: {},
      },
      {
        id: 2,
        network: "n",
        channel: "#pf",
        server_time: 2,
        kind: "join",
        sender: "bob",
        body: null,
        meta: {},
      },
    ];
    const pfKey = "n #pf" as ChannelKey; // matches the mocked channelKey shape
    const membersOfSize = (size: number): Record<string, { nick: string; modes: string[] }[]> => ({
      [pfKey]: Array.from({ length: size }, (_, i) => ({ nick: `m${i}`, modes: [] })),
    });

    beforeEach(() => {
      clearChannelPresencePref(pfKey);
      setScrollback({ [pfKey]: pfFixture });
    });

    afterEach(() => {
      clearChannelPresencePref(pfKey);
    });

    it("SMALL channel (below threshold), unset pref → join row rendered", () => {
      mockMembersByChannel.mockReturnValue(membersOfSize(LARGE_CHANNEL_THRESHOLD - 1));
      render(() => <ScrollbackPane networkSlug="n" channelName="#pf" kind="channel" />);
      expect(screen.getByText("real content")).toBeInTheDocument();
      expect(document.querySelector('[data-kind="join"]')).not.toBeNull();
    });

    it("LARGE channel (at threshold), unset pref → join row auto-hidden, privmsg stays", () => {
      // Proves rows() reads the LIVE count: only the member count differs
      // from the passing case above, and only the join row disappears.
      mockMembersByChannel.mockReturnValue(membersOfSize(LARGE_CHANNEL_THRESHOLD));
      render(() => <ScrollbackPane networkSlug="n" channelName="#pf" kind="channel" />);
      expect(screen.getByText("real content")).toBeInTheDocument();
      expect(document.querySelector('[data-kind="join"]')).toBeNull();
    });

    it("explicit 'show' pref pins the join row visible even on a LARGE channel", () => {
      mockMembersByChannel.mockReturnValue(membersOfSize(LARGE_CHANNEL_THRESHOLD * 10));
      setChannelPresencePref(pfKey, "show");
      render(() => <ScrollbackPane networkSlug="n" channelName="#pf" kind="channel" />);
      expect(document.querySelector('[data-kind="join"]')).not.toBeNull();
    });

    it("explicit 'hide' pref hides the join row even on a SMALL channel", () => {
      mockMembersByChannel.mockReturnValue(membersOfSize(2));
      setChannelPresencePref(pfKey, "hide");
      render(() => <ScrollbackPane networkSlug="n" channelName="#pf" kind="channel" />);
      expect(screen.getByText("real content")).toBeInTheDocument();
      expect(document.querySelector('[data-kind="join"]')).toBeNull();
    });
  });

  // #325 — the presence toggle (🙈, #222) must suppress join/part/quit churn
  // ONLY; it must NOT take the #237 on-JOIN topic line down with it. The bug:
  // the topic-join anchor scanned the FILTERED rows for the operator's own-JOIN
  // row, so when presence-hide dropped that JOIN the anchor vanished and the
  // topic line was never spliced in. The fix anchors to the newest own-JOIN in
  // the UNFILTERED buffer and splices after the last surviving row at-or-before
  // that timeline point (falling back to the buffer head).
  describe("#325 topic-join line survives the presence-hide filter", () => {
    const k325 = "freenode #t325" as ChannelKey; // channelKey mock shape: `${slug} ${name}`
    const topicText = "topic set before vjt joined — #325 witness";
    const seededTopic = () => seedTopic(k325, { text: topicText, set_by: "alice", set_at: null });

    beforeEach(() => {
      setUserNick("vjt");
      clearChannelPresencePref(k325);
      mockMembersByChannel.mockReturnValue({});
      seededTopic();
    });

    afterEach(() => {
      clearChannelPresencePref(k325);
      setUserNick(null);
      // Reset the module-singleton topic store so the seed can't leak into
      // sibling suites (a null-text entry renders no topic-join line).
      seedTopic(k325, { text: null, set_by: null, set_at: null });
    });

    // Regression guard: presence SHOWN (unset pref, small channel) — the line
    // still lands immediately AFTER the operator's own-JOIN row, unchanged.
    it("presence shown: topic-join line renders right after the own-JOIN row", () => {
      setScrollback({
        [k325]: [
          {
            id: 100,
            network: "freenode",
            channel: "#t325",
            server_time: 100,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
          {
            id: 101,
            network: "freenode",
            channel: "#t325",
            server_time: 101,
            kind: "join",
            sender: "vjt",
            body: null,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#t325" kind="channel" />);
      const ownJoin = document.querySelector('[data-kind="join"]');
      const topicJoin = screen.getByTestId("topic-join-line");
      expect(ownJoin).not.toBeNull();
      expect(topicJoin).toHaveTextContent(topicText);
      // topic-join follows the own-JOIN row in DOM order.
      expect(
        (ownJoin as Node).compareDocumentPosition(topicJoin) & Node.DOCUMENT_POSITION_FOLLOWING,
      ).toBeTruthy();
    });

    // THE #325 BUG: presence HIDDEN — the own-JOIN row is filtered out, but the
    // topic line MUST still render (pre-fix it vanished as collateral).
    it("presence hidden: own-JOIN suppressed yet the topic-join line still shows", () => {
      setChannelPresencePref(k325, "hide");
      setScrollback({
        [k325]: [
          {
            id: 100,
            network: "freenode",
            channel: "#t325",
            server_time: 100,
            kind: "privmsg",
            sender: "alice",
            body: "hello",
            meta: {},
          },
          {
            id: 101,
            network: "freenode",
            channel: "#t325",
            server_time: 101,
            kind: "join",
            sender: "vjt",
            body: null,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#t325" kind="channel" />);
      // #222 filter drops the own-JOIN churn row...
      expect(document.querySelector('[data-kind="join"]')).toBeNull();
      // ...but the #237 topic line survives (the whole point of #325).
      expect(screen.getByTestId("topic-join-line")).toHaveTextContent(topicText);
    });

    // Anchor sanity under hide: own-JOIN sandwiched between two visible rows.
    // The line lands between them — after the last surviving row at-or-before
    // the (hidden) JOIN, before the row that came after it.
    it("presence hidden: topic-join line anchors at the JOIN's timeline slot", () => {
      setChannelPresencePref(k325, "hide");
      setScrollback({
        [k325]: [
          {
            id: 200,
            network: "freenode",
            channel: "#t325",
            server_time: 200,
            kind: "privmsg",
            sender: "alice",
            body: "before join",
            meta: {},
          },
          {
            id: 201,
            network: "freenode",
            channel: "#t325",
            server_time: 201,
            kind: "join",
            sender: "vjt",
            body: null,
            meta: {},
          },
          {
            id: 202,
            network: "freenode",
            channel: "#t325",
            server_time: 202,
            kind: "privmsg",
            sender: "carol",
            body: "after join",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#t325" kind="channel" />);
      const before = screen.getByText("before join");
      const after = screen.getByText("after join");
      const topicJoin = screen.getByTestId("topic-join-line");
      // before → topic-join → after
      expect(
        before.compareDocumentPosition(topicJoin) & Node.DOCUMENT_POSITION_FOLLOWING,
      ).toBeTruthy();
      expect(
        topicJoin.compareDocumentPosition(after) & Node.DOCUMENT_POSITION_FOLLOWING,
      ).toBeTruthy();
    });

    // part/rejoin cycle with presence hidden: two own-JOINs in the buffer, both
    // filtered out. Still EXACTLY ONE topic-join line, anchored to the newest.
    it("presence hidden: exactly one topic-join line after a part/rejoin cycle", () => {
      setChannelPresencePref(k325, "hide");
      setScrollback({
        [k325]: [
          {
            id: 300,
            network: "freenode",
            channel: "#t325",
            server_time: 300,
            kind: "join",
            sender: "vjt",
            body: null,
            meta: {},
          },
          {
            id: 301,
            network: "freenode",
            channel: "#t325",
            server_time: 301,
            kind: "privmsg",
            sender: "alice",
            body: "mid",
            meta: {},
          },
          {
            id: 302,
            network: "freenode",
            channel: "#t325",
            server_time: 302,
            kind: "join",
            sender: "vjt",
            body: null,
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#t325" kind="channel" />);
      expect(screen.getAllByTestId("topic-join-line")).toHaveLength(1);
    });
  });

  // #1156 — a presence row armed the reply swipe, slid 72px and delivered
  // nothing, because `replyQuote` has nothing to build from a join. The gate
  // lives at THIS call site: `bindMessageGestures` is DOM-only and is handed
  // the answer, the way `viewportWidth` already is.
  //
  // The binder's own suite proves the gate with a stubbed predicate, which is
  // exactly why this one drives the REAL pane against REAL message kinds: a
  // call site wired to `() => true` would leave every one of those green.
  describe("#1156 — the reply swipe arms only on a row that has a reply", () => {
    // Derived with the pane's own key function (mocked to `${slug} ${name}` at
    // the top of this file) rather than spelled out, so the draft this reads is
    // the draft `appendToCompose` wrote.
    const KEY = channelKey("freenode", "#grappa");
    const CENTER_X = 200; // jsdom's innerWidth is 1024: clear of both edge zones

    const joinThenSpeech: ScrollbackMessage[] = [
      {
        id: 1,
        network: "freenode",
        channel: "#grappa",
        server_time: 1_700_000_000_000,
        kind: "join",
        sender: "carol",
        body: null,
        meta: {},
      },
      {
        id: 2,
        network: "freenode",
        channel: "#grappa",
        server_time: 1_700_000_001_000,
        kind: "privmsg",
        sender: "alice",
        body: "hello",
        meta: {},
      },
    ];

    let composeBox: HTMLDivElement;

    afterEach(() => {
      composeBox.remove();
    });

    // Rows, in render order, with a compose box for `appendToCompose` to find.
    function renderPane(): HTMLElement[] {
      setDraft(KEY, "");
      composeBox = document.createElement("div");
      composeBox.className = "compose-box";
      composeBox.appendChild(document.createElement("textarea"));
      document.body.appendChild(composeBox);
      setScrollback({ [KEY]: joinThenSpeech });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      return screen.getAllByTestId("scrollback-line");
    }

    // A left→right drag on the row itself, past the 40px floor. Samples the
    // slide MID-DRAG: after the release the transform is cleared either way
    // (that is the snap-back), so only the middle of the gesture tells the two
    // behaviours apart.
    //
    // Dead flat on Y, and that is load-bearing: #230's underfill rescue lives
    // on the same container and preventDefaults any DOWNWARD drag while jsdom
    // reports zero geometry, so a single px of dy would hand this test a claim
    // that is not the gesture binder's. dy = 0 leaves the binder as the only
    // possible claimer, and `horizontalClaim` still passes (ax ≥ ay·k).
    function swipeRight(row: HTMLElement): { slid: boolean; claimed: boolean } {
      const Y = 300;
      fireTouchPoint(row, "touchstart", { clientX: CENTER_X, clientY: Y });
      const m1 = fireTouchPoint(row, "touchmove", { clientX: CENTER_X + 30, clientY: Y });
      const slid = row.style.transform !== "";
      const m2 = fireTouchPoint(row, "touchmove", { clientX: CENTER_X + 60, clientY: Y });
      fireTouchPoint(row, "touchend", { clientX: CENTER_X + 90, clientY: Y });
      return { slid, claimed: m1.defaultPrevented || m2.defaultPrevented };
    }

    it("a join row does not follow the finger and does not claim the drag", () => {
      const [joinRow] = renderPane();
      if (joinRow === undefined) throw new Error("no join row rendered");
      expect(joinRow.dataset.kind).toBe("join");

      const { slid, claimed } = swipeRight(joinRow);

      expect(slid).toBe(false);
      // Unclaimed, so the row keeps its native drag-to-select.
      expect(claimed).toBe(false);
    });

    // Regression guard, green before the fix too: `replyToMessage` was already
    // a no-op on a join. It is the SLIDE above that was the lie.
    it("a join row still leaves the compose box empty", () => {
      const [joinRow] = renderPane();
      if (joinRow === undefined) throw new Error("no join row rendered");
      expect(getDraft(KEY)).toBe(""); // pre-state: a filled draft would prove nothing

      swipeRight(joinRow);

      expect(getDraft(KEY)).toBe("");
    });

    // The predicate is `replyQuote(msg) !== null`, NOT a fresh `isContentKind`
    // call: the swipe must agree with the menu's Reply item exactly, and the
    // kinds are only the loudest reason a row has nothing to quote. #1123 —
    // a message that was nothing but a quote of another leaves an empty body
    // once the nesting is cut, and it is a privmsg. It promises nothing either.
    it("a privmsg with nothing but a quote in it does not arm the swipe", () => {
      setDraft(KEY, "");
      composeBox = document.createElement("div");
      composeBox.className = "compose-box";
      composeBox.appendChild(document.createElement("textarea"));
      document.body.appendChild(composeBox);
      setScrollback({
        [KEY]: [
          {
            id: 1,
            network: "freenode",
            channel: "#grappa",
            server_time: 1_700_000_000_000,
            kind: "privmsg",
            sender: "alice",
            body: "<bob> the thing I am answering<< ",
            meta: {},
          },
        ],
      });
      render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);
      const row = screen.getByTestId("scrollback-line");
      expect(row.dataset.kind).toBe("privmsg"); // a CONTENT kind, and still no reply in it

      const { slid } = swipeRight(row);

      expect(slid).toBe(false);
      expect(getDraft(KEY)).toBe("");
    });

    it("swiping the privmsg row beside it still quotes it into the compose box", () => {
      const speechRow = renderPane()[1];
      if (speechRow === undefined) throw new Error("no privmsg row rendered");
      expect(speechRow.dataset.kind).toBe("privmsg");

      swipeRight(speechRow);

      expect(getDraft(KEY)).toBe("<alice> hello << ");
    });
  });
});

// #162 — a slash verb's answer prints INTO the window, one row per line. The
// pane's half: the `commandOutput` entries become rows at the moment they were
// given. Own channels per test for the same reason the #1914 block below
// spells out: the store is a module singleton whose only emptier is an
// identity rotation.
describe("#162 command output rows", () => {
  let n = 0;
  const freshChannel = (): string => {
    n += 1;
    return `#t162-${n}`;
  };
  const keyFor = (chan: string) => `freenode ${chan}` as ChannelKey;
  const msg = (chan: string, id: number, server_time: number): ScrollbackMessage => ({
    id,
    network: "freenode",
    channel: chan,
    server_time,
    kind: "privmsg",
    sender: "alice",
    body: "hello",
    meta: {},
  });
  const mount = (chan: string) =>
    render(() => <ScrollbackPane networkSlug="freenode" channelName={chan} kind="channel" />);

  beforeEach(() => {
    setUserNick("vjt");
    mockMembersByChannel.mockReturnValue({});
  });

  it("renders the header row, then one indented row per member, in order", () => {
    const chan = freshChannel();
    appendCommandOutput(keyFor(chan), [
      { label: "Ignore list for freenode:", text: "", indent: false },
      { label: null, text: "spambot!*@*", indent: true },
      { label: null, text: "*!*@*.evil.example", indent: true },
    ]);
    setScrollback({ [keyFor(chan)]: [msg(chan, 1, 1000)] });
    mount(chan);

    const rows = screen.getAllByTestId("command-output-line");
    expect(rows).toHaveLength(3);
    expect(rows[0]).toHaveTextContent("Ignore list for freenode:");
    expect(rows[0]).not.toHaveClass("scrollback-command-output-indent");
    expect(rows[1]).toHaveTextContent("spambot!*@*");
    expect(rows[1]).toHaveClass("scrollback-command-output-indent");
    expect(rows[2]).toHaveTextContent("*!*@*.evil.example");
    expect(rows[2]).toHaveClass("scrollback-command-output-indent");
  });

  // The bug Gabriele hit: `/ignore` then `/topic` printed the topic ABOVE the
  // ignore rows. Each ephemeral kind used to be woven in its own pass anchored
  // only on messages, so the later-asked `/topic` never saw the `/ignore` rows
  // and went past them. A message AFTER both is what exposed it.
  it("keeps ask order across kinds — a /topic asked after /ignore renders below it", () => {
    const chan = freshChannel();
    const now = vi.spyOn(Date, "now");
    now.mockReturnValueOnce(2000);
    appendCommandOutput(keyFor(chan), [{ label: "Ignore:", text: "added x!*@*", indent: false }]);
    now.mockReturnValueOnce(2500);
    appendTopicShow(keyFor(chan), chan, { text: "beta", set_by: "vjt", set_at: null });
    now.mockRestore();
    setScrollback({ [keyFor(chan)]: [msg(chan, 1, 1000), msg(chan, 2, 3000)] });
    mount(chan);

    const kinds = Array.from(
      document.querySelectorAll('[data-kind="command-output"], [data-kind="topic-show"]'),
    ).map((el) => el.getAttribute("data-kind"));
    expect(kinds).toEqual(["command-output", "topic-show"]);
  });

  // An empty window is exactly where an operator types a verb first; the
  // early-return for "nothing to show" must not swallow the answer.
  it("renders in a window with no messages at all", () => {
    const chan = freshChannel();
    appendCommandOutput(keyFor(chan), [
      { label: "Unignore:", text: "removed spambot!*@*", indent: false },
    ]);
    setScrollback({ [keyFor(chan)]: [] });
    mount(chan);

    expect(screen.getByTestId("command-output-line")).toHaveTextContent(
      "Unignore: removed spambot!*@*",
    );
  });
});

// issue 2486 — our asking to start an encrypted chat is a card in the query's
// timeline (vjt's ruling R4), woven at the request's `at` like the other
// presentational rows. Own peer per test: the requests mirror is a module
// singleton, emptied only by an identity rotation, so each test drops what it
// put.
describe("issue 2486 encrypted-chat request card", () => {
  let n = 0;
  let held: E2eRequestsWireRequest[] = [];
  const freshPeer = (): string => {
    n += 1;
    return `peer2486x${n}`;
  };
  const keyFor = (peer: string) => `freenode ${peer}` as ChannelKey;
  const msg = (peer: string, id: number, server_time: number): ScrollbackMessage => ({
    id,
    network: "freenode",
    channel: peer,
    server_time,
    kind: "privmsg",
    sender: peer,
    body: `line ${id}`,
    meta: {},
  });
  const hold = (
    peer: string,
    state: "incoming" | "outgoing" | "refused",
    at: number,
  ): E2eRequestsWireRequest => {
    const request: E2eRequestsWireRequest = {
      id: 2486_000 + n * 10 + held.length,
      peer,
      state,
      payload: null,
      at: new Date(at).toISOString(),
      expires_at: state === "refused" ? null : new Date(Date.now() + 86_400_000).toISOString(),
    };
    held.push(request);
    putE2eRequest("freenode", request);
    return request;
  };
  // What the pane renders, in order: message rows by id, the card by its state.
  const order = (): string[] =>
    Array.from(
      document.querySelectorAll(
        '[data-testid="scrollback-line"], [data-testid="e2e-request-card"]',
      ),
    ).map((el) =>
      el.getAttribute("data-testid") === "e2e-request-card"
        ? `card:${el.getAttribute("data-state")}`
        : `msg:${el.getAttribute("data-msg-id")}`,
    );
  const mount = (peer: string, kind: "query" | "channel" = "query") =>
    render(() => <ScrollbackPane networkSlug="freenode" channelName={peer} kind={kind} />);

  beforeEach(() => {
    setUserNick("vjt");
    mockMembersByChannel.mockReturnValue({});
  });

  afterEach(() => {
    for (const request of held) dropE2eRequest("freenode", request.id);
    held = [];
  });

  it("sits in the timeline at the request's `at`, between the lines before and after it", () => {
    const peer = freshPeer();
    hold(peer, "outgoing", 2_000);
    setScrollback({ [keyFor(peer)]: [msg(peer, 1, 1_000), msg(peer, 2, 3_000)] });
    mount(peer);

    expect(order()).toEqual(["msg:1", "card:pending", "msg:2"]);
  });

  it("moves to where its new state began: an answer reads where it came", () => {
    const peer = freshPeer();
    const request = hold(peer, "outgoing", 2_000);
    setScrollback({ [keyFor(peer)]: [msg(peer, 1, 1_000), msg(peer, 2, 3_000)] });
    mount(peer);

    putE2eRequest("freenode", {
      ...request,
      state: "refused",
      at: new Date(4_000).toISOString(),
      expires_at: null,
    });

    expect(order()).toEqual(["msg:1", "msg:2", "card:refused"]);
  });

  it("the peer's asking weaves no card: it is the pinned banner's", () => {
    const peer = freshPeer();
    hold(peer, "incoming", 2_000);
    setScrollback({ [keyFor(peer)]: [msg(peer, 1, 1_000)] });
    mount(peer);

    expect(order()).toEqual(["msg:1"]);
    expect(screen.getByTestId("e2e-request-banner")).toBeInTheDocument();
  });

  // grappa opens the query when the peer asks, so it is usually empty: the
  // peer's asking must leave "no messages yet" standing under its banner.
  it("the peer's asking in an empty query leaves it empty", () => {
    const peer = freshPeer();
    hold(peer, "incoming", 2_000);
    setScrollback({ [keyFor(peer)]: [] });
    mount(peer);

    expect(screen.getByText("no messages yet")).toBeInTheDocument();
    expect(screen.getByTestId("e2e-request-banner")).toBeInTheDocument();
  });

  // Asking is done from the rail of a query that may hold nothing yet; the
  // early return for "nothing to show" must not swallow the card.
  it("renders in a query with no messages at all", () => {
    const peer = freshPeer();
    hold(peer, "outgoing", 2_000);
    setScrollback({ [keyFor(peer)]: [] });
    mount(peer);

    expect(order()).toEqual(["card:pending"]);
  });

  it("is presentational: no scrollback-line testid and no message id", () => {
    const peer = freshPeer();
    hold(peer, "refused", 2_000);
    setScrollback({ [keyFor(peer)]: [msg(peer, 1, 1_000)] });
    mount(peer);

    const card = screen.getByTestId("e2e-request-card");
    expect(card.closest("[data-msg-id]")).toBeNull();
    expect(card.closest('[data-testid="scrollback-line"]')).toBeNull();
  });
});

// #1914 — `/topic` prints the topic INTO the window. The command handler drops
// a frozen snapshot into `topicShow`; the pane's `rows()` memo turns it into a
// presentational row at the moment it was asked. These pin the pane's half.
//
// Each test takes its OWN channel, because `topicShow` is a module singleton
// with no reset seam: its only emptier is an identity rotation, and adding a
// test-only door to production code to work around a shared fixture would be
// the tail wagging the dog. Distinct keys make the isolation structural.
describe("#1914 /topic answer row", () => {
  const topic = { text: "beta — https://grappa.chat", set_by: "vjt", set_at: null };
  let n = 0;

  const msg = (chan: string, id: number, server_time: number): ScrollbackMessage => ({
    id,
    network: "freenode",
    channel: chan,
    server_time,
    kind: "privmsg",
    sender: "alice",
    body: "hello",
    meta: {},
  });

  // Returns the fresh channel name so the caller can seed + assert against it.
  const freshChannel = (): string => {
    n += 1;
    return `#t1914-${n}`;
  };
  const keyFor = (chan: string) => `freenode ${chan}` as ChannelKey;
  const mount = (chan: string) =>
    render(() => <ScrollbackPane networkSlug="freenode" channelName={chan} kind="channel" />);

  beforeEach(() => {
    setUserNick("vjt");
    mockMembersByChannel.mockReturnValue({});
  });

  it("renders the topic text and the setter meta", () => {
    const chan = freshChannel();
    appendTopicShow(keyFor(chan), chan, topic);
    setScrollback({ [keyFor(chan)]: [msg(chan, 1, 1000)] });
    mount(chan);

    const row = screen.getByTestId("topic-show-line");
    expect(row).toHaveTextContent(`Topic for ${chan}:`);
    expect(row).toHaveTextContent("beta — https://grappa.chat");
    expect(row).toHaveTextContent("set by vjt");
  });

  // The operator ASKED. Silence would read as a broken verb, so the empty
  // topic gets an answer of its own rather than no row at all.
  it("answers 'No topic set' rather than rendering nothing", () => {
    const chan = freshChannel();
    appendTopicShow(keyFor(chan), chan, { text: null, set_by: null, set_at: null });
    setScrollback({ [keyFor(chan)]: [msg(chan, 1, 1000)] });
    mount(chan);

    expect(screen.getByTestId("topic-show-line")).toHaveTextContent(`No topic set for ${chan}`);
  });

  // An empty window is exactly where an operator types /topic first; the early
  // "no rows" return in the memo must not swallow the answer.
  it("renders in a window with no messages at all", () => {
    const chan = freshChannel();
    appendTopicShow(keyFor(chan), chan, topic);
    setScrollback({ [keyFor(chan)]: [] });
    mount(chan);

    expect(screen.getByTestId("topic-show-line")).toBeInTheDocument();
  });

  // Asking twice prints twice — it is a log of what was asked, not a banner.
  it("prints one row per invocation", () => {
    const chan = freshChannel();
    appendTopicShow(keyFor(chan), chan, topic);
    appendTopicShow(keyFor(chan), chan, topic);
    setScrollback({ [keyFor(chan)]: [msg(chan, 1, 1000)] });
    mount(chan);

    expect(screen.getAllByTestId("topic-show-line")).toHaveLength(2);
  });

  // Presentational, like the #237 join line: it must stay out of the row
  // counts and the read-cursor walk, so it is not a `scrollback-line` and
  // carries no `data-msg-id`.
  it("is presentational — no scrollback-line testid, no message id", () => {
    const chan = freshChannel();
    appendTopicShow(keyFor(chan), chan, topic);
    setScrollback({ [keyFor(chan)]: [msg(chan, 1, 1000)] });
    mount(chan);

    const row = screen.getByTestId("topic-show-line");
    expect(row.dataset.msgId).toBeUndefined();
    expect(screen.getAllByTestId("scrollback-line")).toHaveLength(1);
  });

  // Interleaved by wallclock, like an invite-ack: the answer belongs where it
  // was asked, not pinned under whatever arrived afterwards.
  it("sits before a message that arrived after the ask", () => {
    const chan = freshChannel();
    appendTopicShow(keyFor(chan), chan, topic);
    const at = Date.now();
    setScrollback({
      [keyFor(chan)]: [msg(chan, 1, at - 10_000), msg(chan, 2, at + 10_000)],
    });
    mount(chan);

    const rows = Array.from(
      document.querySelectorAll("[data-testid='scrollback-line'],[data-testid='topic-show-line']"),
    ).map((r) => r.getAttribute("data-testid"));
    expect(rows).toEqual(["scrollback-line", "topic-show-line", "scrollback-line"]);
  });
});

// issue 2086 — vjt (#it-opers, 2026-09-11): "sul reply facciamo sì che il
// colore della parte quotata sia più muted, cosi si vede di più il messaggio
// inviato". The dimming itself is proven at the renderer (MircText.test.tsx);
// what belongs HERE is that a real scrollback row shows it — the pane is the
// surface the operator actually looks at, and a class that never reaches a
// message body would pass every unit test and change nothing on screen.
describe("issue 2086 reply-quote dimming in the pane", () => {
  const CHAN = "#t2086";
  const KEY_2086 = `freenode ${CHAN}` as ChannelKey;

  const msg = (id: number, body: string, kind: ScrollbackMessage["kind"]): ScrollbackMessage => ({
    id,
    network: "freenode",
    channel: CHAN,
    server_time: 1_700_000_000_000 + id,
    kind,
    sender: "alice",
    body,
    meta: {},
  });

  const mount = () =>
    render(() => <ScrollbackPane networkSlug="freenode" channelName={CHAN} kind="channel" />);

  beforeEach(() => {
    setUserNick("vjt");
    mockMembersByChannel.mockReturnValue({});
  });

  it("dims the quoted head of a message row and leaves the answer at full weight", () => {
    setScrollback({ [KEY_2086]: [msg(1, "<bob> ciao mondo << sì certo", "privmsg")] });
    mount();

    const row = screen.getByTestId("scrollback-line");
    const dimmed = Array.from(row.querySelectorAll(".scrollback-reply-quote"))
      .map((el) => el.textContent)
      .join("");
    expect(dimmed).toBe("<bob> ciao mondo << ");
    // Muted, not hidden: the whole line is still readable in the row.
    expect(row).toHaveTextContent("<bob> ciao mondo << sì certo");
  });

  // The negative control that keeps this from becoming a `<<` search on the
  // surface where ordinary prose actually arrives.
  it("leaves an ordinary message that merely contains `<<` alone", () => {
    setScrollback({ [KEY_2086]: [msg(2, "shift << 2 gives four", "privmsg")] });
    mount();

    const row = screen.getByTestId("scrollback-line");
    expect(row.querySelector(".scrollback-reply-quote")).toBeNull();
    expect(row).toHaveTextContent("shift << 2 gives four");
  });
});

// issue 2418 — a native Copy over a scrollback selection was lost whenever
// traffic landed in ANOTHER window. The `rows()` memo reads whole-window
// records (`scrollbackByChannel`, `topicByChannel`, …), so a write for any key
// re-ran it; every run built fresh row objects, and the ref-keyed `<For>`
// replaced every row node. Removing the node a Range boundary sits in moves
// the boundary to the parent (DOM spec, which jsdom implements), so the
// selection collapsed and the browser's Copy wrote nothing.
//
// What has to survive is the operator's state, so these assert the row NODE
// and the live selection's TEXT, not how often anything re-ran.
describe("issue 2418 — a change in another window keeps this pane's rows and selection", () => {
  const HERE = "freenode #grappa" as ChannelKey; // channelKey mock shape: `${slug} ${name}`
  const ELSEWHERE = "freenode #other" as ChannelKey;
  const elsewhereRow = (id: number): ScrollbackMessage => ({
    id,
    network: "freenode",
    channel: "#other",
    server_time: 1_700_000_100_000 + id,
    kind: "privmsg",
    sender: "carol",
    body: `elsewhere ${id}`,
    meta: {},
  });

  const mount = () =>
    render(() => <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />);

  // The write a live arrival makes: a new record, this window's array untouched.
  const arriveElsewhere = () =>
    setScrollback((prev) => ({
      ...prev,
      [ELSEWHERE]: [...(prev[ELSEWHERE] ?? []), elsewhereRow(11)],
    }));

  // The operator's drag, done the way the browser records it: one Range in the
  // document selection, spanning the first row's contents.
  const selectFirstRow = (): { row: HTMLElement; text: string } => {
    const row = screen.getAllByTestId("scrollback-line")[0] as HTMLElement;
    const range = document.createRange();
    range.selectNodeContents(row);
    const selection = window.getSelection();
    selection?.removeAllRanges();
    selection?.addRange(range);
    const text = selection?.toString() ?? "";
    // Pre-state: the selection really holds the row, or "unchanged" below
    // would be comparing two empty strings.
    expect(text).toContain("hello");
    return { row, text };
  };

  const expectRowAndSelectionKept = (row: HTMLElement, text: string) => {
    expect(row.isConnected).toBe(true);
    expect(screen.getAllByTestId("scrollback-line")[0]).toBe(row);
    expect(window.getSelection()?.toString()).toBe(text);
  };

  const ownJoin: ScrollbackMessage = {
    id: 4,
    network: "freenode",
    channel: "#grappa",
    server_time: 1_700_000_003_000,
    kind: "join",
    sender: "vjt",
    body: null,
    meta: {},
  };
  const noTopic = { text: null, set_by: null, set_at: null };

  beforeEach(() => {
    setScrollback({ [HERE]: fixture, [ELSEWHERE]: [elsewhereRow(10)] });
  });

  afterEach(() => {
    window.getSelection()?.removeAllRanges();
    setUserNick(null);
    // The topic store is a real module singleton: reset both keys so a seed
    // cannot leak into a sibling suite (a null-text entry renders no line).
    seedTopic(HERE, noTopic);
    seedTopic(ELSEWHERE, noTopic);
  });

  // The reported trigger: the arrival that bumps another window's badge.
  it("an arrival in another window leaves the rows and the selection in place", () => {
    mount();
    const { row, text } = selectFirstRow();

    arriveElsewhere();

    expectRowAndSelectionKept(row, text);
  });

  // A second whole-window record the memo reads, so the guard is shown to sit
  // on the rows and not on the one store the report happened to name.
  it("a topic change in another channel leaves the rows and the selection in place", () => {
    mount();
    const { row, text } = selectFirstRow();

    seedTopic(ELSEWHERE, { text: "a topic somewhere else", set_by: "carol", set_at: null });

    expectRowAndSelectionKept(row, text);
  });

  // The on-JOIN topic line is rebuilt as a fresh object on every run. A guard
  // that compared rows by reference alone would call it changed every time and
  // rebuild the pane anyway — in every channel that carries a topic line.
  it("an arrival elsewhere keeps the rows while this pane carries a topic line", () => {
    setUserNick("vjt");
    setScrollback((prev) => ({ ...prev, [HERE]: [...fixture, ownJoin] }));
    seedTopic(HERE, { text: "the topic here", set_by: "alice", set_at: null });
    mount();
    expect(screen.getByTestId("topic-join-line")).toHaveTextContent("the topic here");
    const { row, text } = selectFirstRow();

    arriveElsewhere();

    expectRowAndSelectionKept(row, text);
  });

  // Controls: the guard must not swallow a change that IS this window's.
  it("an arrival in this window still renders", () => {
    mount();
    expect(screen.getAllByTestId("scrollback-line")).toHaveLength(3);

    setScrollback((prev) => ({
      ...prev,
      [HERE]: [...fixture, { ...(fixture[0] as ScrollbackMessage), id: 5, body: "fresh here" }],
    }));

    expect(screen.getAllByTestId("scrollback-line")).toHaveLength(4);
    expect(screen.getByText("fresh here")).toBeInTheDocument();
  });

  // The topic row keeps its id across a topic edit, so a guard that compared
  // ids (or stopped at the row's top level) would keep the stale text here.
  it("a topic edit on this channel still re-renders the topic line", () => {
    setUserNick("vjt");
    setScrollback((prev) => ({ ...prev, [HERE]: [...fixture, ownJoin] }));
    seedTopic(HERE, { text: "the old topic", set_by: "alice", set_at: null });
    mount();
    expect(screen.getByTestId("topic-join-line")).toHaveTextContent("the old topic");

    seedTopic(HERE, { text: "the new topic", set_by: "alice", set_at: null });

    expect(screen.getByTestId("topic-join-line")).toHaveTextContent("the new topic");
  });
});

// issue 2418 — the comparator behind the `rows()` guard. Reading "equal" when
// the render would differ is the one failure it must never have: the pane
// would keep a stale row. So anything whose state is not a plain object's own
// keys (a Date, a Map, a class instance) must read as CHANGED, never equal.
describe("samePlainData — the rows() guard's comparator (issue 2418)", () => {
  it("reads equal plain data built twice as equal", () => {
    expect(
      samePlainData(
        { a: 1, line: { text: "t", meta: null } },
        { a: 1, line: { text: "t", meta: null } },
      ),
    ).toBe(true);
  });

  it("reads a change inside a nested object as a change", () => {
    expect(samePlainData({ line: { text: "old" } }, { line: { text: "new" } })).toBe(false);
  });

  it("never reads a key present on one side only as equal, even when undefined", () => {
    expect(samePlainData({ a: undefined }, { b: undefined })).toBe(false);
  });

  it("reads two different Dates as changed", () => {
    expect(samePlainData({ at: new Date(1) }, { at: new Date(2) })).toBe(false);
  });

  it("reads two different Maps as changed", () => {
    expect(samePlainData({ m: new Map([["k", 1]]) }, { m: new Map([["k", 2]]) })).toBe(false);
  });

  it("reads an array and an object with the same index keys as changed", () => {
    expect(samePlainData(["x"], { 0: "x" })).toBe(false);
  });
});

// issue 2512 — a source that holds every line itself: the encrypted query's
// (`EncryptedChatPane`), whose messages live on the device. The pane reads its
// lines and read state from the source it is handed, gives the reader's
// progress back to it, draws what it adds to a line, and has no history to
// page in: nothing reaches grappa's scrollback or its read cursor.
describe("issue 2512 — a source that holds every line", () => {
  const name = "$e2e:bob";
  const line = (id: number, body: string): ScrollbackMessage => ({
    id,
    network: "freenode",
    channel: name,
    server_time: 1_700_000_000_000 + id * 1_000,
    kind: "privmsg",
    sender: "bob",
    body,
    meta: {},
  });
  const deviceSource = (): ScrollbackSource & { read: ReturnType<typeof vi.fn> } => {
    const read = vi.fn();
    return {
      read,
      messages: (key) =>
        key === `freenode ${name}` ? [line(1, "uno"), line(2, "due")] : undefined,
      getReadCursor: () => 1,
      setCursorIfAdvances: (slug, channel, id) => read(slug, channel, id),
      ownSendSubmitted: () => null,
      lastOwnSend: () => null,
      history: null,
      slots: (msg) => ({
        marker: <span data-testid="source-marker" />,
        trailer: <span data-testid="source-trailer">{msg.body}</span>,
      }),
      arriving: () => [],
    };
  };
  const renderDevice = (source: ScrollbackSource) =>
    render(() => (
      <SourcedPane source={source} networkSlug="freenode" channelName={name} kind="encrypted" />
    ));

  it("draws the source's lines with what it adds to each, the unread marker where its cursor says", async () => {
    renderDevice(deviceSource());
    const lines = screen.getAllByTestId("scrollback-line");
    expect(lines.map((l) => l.querySelector(".scrollback-body")?.textContent)).toEqual([
      "uno",
      "due",
    ]);
    expect(lines.map((l) => l.querySelector("[data-testid=source-trailer]")?.textContent)).toEqual([
      "uno",
      "due",
    ]);
    expect(lines.every((l) => l.querySelector("[data-testid=source-marker]") !== null)).toBe(true);
    expect(screen.getByTestId("unread-marker").nextElementSibling).toBe(lines[1]);
  });

  it("gives the reader's progress to the source, never to grappa's cursor", async () => {
    const source = deviceSource();
    renderDevice(source);
    await waitFor(() => expect(source.read).toHaveBeenCalledWith("freenode", name, 2), {
      timeout: 2_000,
    });
    expect(mockSetCursorIfAdvances).not.toHaveBeenCalled();
  });

  it("pages nothing: no older page at the top, no catch-up on the way back to the tab", async () => {
    renderDevice(deviceSource());
    const list = screen.getByTestId("scrollback");
    list.dispatchEvent(new Event("pointerdown", { bubbles: true }));
    list.scrollTop = 0;
    list.dispatchEvent(new Event("scroll"));
    setDocVisible(false);
    setDocVisible(true);
    await new Promise((resolve) => setTimeout(resolve, 0));

    expect(loadMore).not.toHaveBeenCalled();
    expect(loadNewer).not.toHaveBeenCalled();
    const scrollback = await import("../lib/scrollback");
    expect(scrollback.refreshScrollback).not.toHaveBeenCalled();
  });
});

// issue 2577 — a message on its way to the window: an encrypted peer's message
// grappa announced at its first line (`ScrollbackSource.arriving`). The pane
// draws each after every line, in the order they began to arrive, as no line
// at all: no message id, no unread, nothing the line gestures reach. When one
// lands, its line takes the arrival's place, and a pane that was following the
// tail keeps following it although the row count did not move.
describe("issue 2577 — messages on their way to the window", () => {
  const name = "$e2e:bob";
  const key = `freenode ${name}`;
  const line = (id: number, body: string): ScrollbackMessage => ({
    id,
    network: "freenode",
    channel: name,
    server_time: 1_700_000_000_000 + id * 1_000,
    kind: "privmsg",
    sender: "bob",
    body,
    meta: {},
  });
  const [lines, setLines] = createSignal<ScrollbackMessage[]>([]);
  const [arriving, setArriving] = createSignal<ArrivingLine[]>([]);
  // Read up to the first line: the divider sits above the second, and stays
  // there (the freeze contract), so a line landing in place of an arrival
  // changes no row count.
  const source: ScrollbackSource = {
    messages: (k) => (k === key ? lines() : undefined),
    getReadCursor: () => 1,
    setCursorIfAdvances: vi.fn(),
    ownSendSubmitted: () => null,
    lastOwnSend: () => null,
    history: null,
    slots: () => ({ marker: null, trailer: null }),
    arriving: (k) => (k === key ? arriving() : []),
  };
  const renderDevice = () =>
    render(() => (
      <SourcedPane source={source} networkSlug="freenode" channelName={name} kind="encrypted" />
    ));
  const rowsOf = (list: HTMLElement) => Array.from(list.children) as HTMLElement[];

  let origScrollIntoView: typeof Element.prototype.scrollIntoView;
  beforeEach(() => {
    setLines([line(1, "uno"), line(2, "due")]);
    setArriving([]);
    origScrollIntoView = Element.prototype.scrollIntoView;
    // biome-ignore lint/suspicious/noExplicitAny: jsdom Element type compat
    (Element.prototype as any).scrollIntoView = vi.fn();
  });
  afterEach(() => {
    Element.prototype.scrollIntoView = origScrollIntoView;
  });

  it("draws each arrival after every line, in the order they began, with its sender and no message id", () => {
    setArriving([
      { id: "AaZaARRDyBk-m1", nick: "bob", at: 1_700_000_010_000 },
      { id: "AaZaARRDyBk-m2", nick: "bob", at: 1_700_000_011_000 },
    ]);
    renderDevice();
    const list = screen.getByTestId("scrollback");
    const shown = screen.getAllByTestId("scrollback-arriving");

    expect(shown).toHaveLength(2);
    expect(rowsOf(list).slice(-2)).toEqual(shown);
    expect(shown.map((row) => row.dataset.nick)).toEqual(["bob", "bob"]);
    expect(shown[0]?.querySelector(".scrollback-time")?.textContent).toBe(
      formatTime(1_700_000_010_000),
    );
    expect(shown[0]?.querySelector(".scrollback-arriving-sender")?.textContent).toContain("bob");
    // In place of a text: a cloud with a name, so a screen reader hears what it is.
    const cloud = shown[0]?.querySelector(".scrollback-arriving-cloud");
    expect(cloud?.getAttribute("role")).toBe("img");
    expect(cloud?.getAttribute("aria-label")).toBe("an encrypted message from bob is arriving");
    expect(cloud?.textContent).toBe("");
    // No line: nothing a message query, the unread math or a gesture reaches.
    expect(shown.every((row) => !row.hasAttribute("data-msg-id"))).toBe(true);
    expect(screen.getAllByTestId("scrollback-line")).toHaveLength(2);
    expect(screen.getByTestId("unread-marker").nextElementSibling).toBe(
      screen.getAllByTestId("scrollback-line")[1],
    );
  });

  it("a line landing in place of its arrival is followed to the tail, one row in and one out", async () => {
    setArriving([{ id: "AaZaARRDyBk-m3", nick: "bob", at: 1_700_000_010_000 }]);
    renderDevice();
    const list = screen.getByTestId("scrollback") as HTMLDivElement;
    const oneFrame = (): Promise<void> => new Promise((r) => requestAnimationFrame(() => r()));
    const flushFrames = async (n: number): Promise<void> => {
      for (let i = 0; i < n; i += 1) await oneFrame();
    };
    await flushFrames(3);
    // The operator has touched the pane: the divider's activation is handed
    // back, so what moves the pane below can only be the tail-follow.
    list.dispatchEvent(new Event("pointerdown", { bubbles: true }));

    const CLIENT = 500;
    let height = 1000;
    Object.defineProperty(list, "clientHeight", { value: CLIENT, configurable: true });
    Object.defineProperty(list, "scrollHeight", { get: () => height, configurable: true });
    Object.defineProperty(list, "scrollTop", {
      value: height - CLIENT,
      writable: true,
      configurable: true,
    });
    Object.defineProperty(list.lastElementChild, "offsetHeight", { value: 36, configurable: true });
    // Past the mount's own settle poll (at most SETTLE_MAX_FRAMES, 30): a poll
    // still running when the line lands would catch the growth by itself and
    // tail the pane whether or not the landing re-ran the tail-follow.
    await flushFrames(40);
    const before = rowsOf(list).length;
    // Pre-state: following, at the tail, the arrival the last row.
    expect(list.scrollTop).toBe(height - CLIENT);
    expect(list.lastElementChild?.getAttribute("data-testid")).toBe("scrollback-arriving");

    // The message lands, and wraps: taller than the cloud it replaces.
    batch(() => {
      setLines([line(1, "uno"), line(2, "due"), line(3, "a message long enough to wrap")]);
      setArriving([]);
    });
    height += 30;
    Object.defineProperty(list.lastElementChild, "offsetHeight", { value: 66, configurable: true });
    await flushFrames(3);

    expect(rowsOf(list)).toHaveLength(before);
    expect(screen.queryByTestId("scrollback-arriving")).toBeNull();
    expect(list.lastElementChild?.getAttribute("data-testid")).toBe("scrollback-line");
    expect(list.scrollTop).toBe(height - CLIENT);
  });
});

// issue 2803 — the store may hold less than the window has: rows newer than the
// last drawn one exist on the server. The bottom of the pane is then not the
// tail, and nothing may treat it as such.
describe("ScrollbackPane — a window whose tail is not held (issue 2803)", () => {
  const KEY = "freenode #grappa" as ChannelKey;
  const CLIENT = 300;
  let origScrollIntoView: typeof Element.prototype.scrollIntoView;

  beforeEach(() => {
    setReadCursorStore({});
    setFarBehind({});
    setMeasuredUnread({});
    returnToTailSpy.mockImplementation(() => Promise.resolve(true));
    origScrollIntoView = Element.prototype.scrollIntoView;
    Element.prototype.scrollIntoView = vi.fn();
  });
  afterEach(() => {
    Element.prototype.scrollIntoView = origScrollIntoView;
  });

  const rowsUpTo = (n: number): ScrollbackMessage[] =>
    Array.from({ length: n }, (_, i) => ({
      id: i + 1,
      network: "freenode",
      channel: "#grappa",
      server_time: i + 1,
      kind: "privmsg" as const,
      sender: "alice",
      body: `line ${i + 1}`,
      meta: {},
    }));
  const frames = async (n: number): Promise<void> => {
    for (let i = 0; i < n; i++) await new Promise((r) => requestAnimationFrame(() => r(undefined)));
  };
  const scrollTo = (list: HTMLDivElement, top: number): void => {
    list.scrollTop = top;
    list.dispatchEvent(new Event("scroll"));
  };
  const following = (list: HTMLDivElement): string | undefined => list.dataset.follow;

  // Ten rows of 100 px in a box of 300, the reader at the top: up.
  const mountUp = async () => {
    setScrollback({ [KEY]: rowsUpTo(10) });
    const view = render(() => (
      <ScrollbackPane networkSlug="freenode" channelName="#grappa" kind="channel" />
    ));
    const list = screen.getByTestId("scrollback") as HTMLDivElement;
    Object.defineProperty(list, "clientHeight", { value: CLIENT, configurable: true });
    Object.defineProperty(list, "scrollHeight", {
      get: () => list.querySelectorAll(".scrollback-line").length * 100,
      configurable: true,
    });
    Object.defineProperty(list, "scrollTop", { value: 700, writable: true, configurable: true });
    list.querySelectorAll(".scrollback-line").forEach((row, i) => {
      Object.defineProperty(row, "offsetTop", { value: i * 100, configurable: true });
      Object.defineProperty(row, "offsetHeight", { value: 100, configurable: true });
    });
    // Past the mount's own activation and settle poll.
    await frames(40);
    scrollTo(list, 700);
    scrollTo(list, 0);
    expect(following(list)).toBe("off");
    mockSetCursorIfAdvances.mockClear();
    return { list, ...view };
  };

  it("the bottom of the held rows does not arm the follow", async () => {
    const { list } = await mountUp();
    setUnheld({ [KEY]: true });
    scrollTo(list, 700);
    expect(following(list)).toBe("off");
    expect(readingAtTailKey()).toBeNull();
    expect(screen.queryByTestId("scroll-to-bottom")).not.toBeNull();
  });

  it("the page that lands there leaves the reader and their cursor where they are", async () => {
    const { list } = await mountUp();
    setUnheld({ [KEY]: true });
    scrollTo(list, 700);
    setScrollback({ [KEY]: rowsUpTo(30) });
    // Laid out: without a box the tail-follow would never write, armed or not.
    Object.defineProperty(list.lastElementChild, "offsetHeight", {
      value: 100,
      configurable: true,
    });
    await frames(5);
    expect(list.scrollTop).toBe(700);
    expect(mockSetCursorIfAdvances).not.toHaveBeenCalledWith("freenode", "#grappa", 30);
  });

  it("learning that nothing is missing arms it, with no scroll event to say so", async () => {
    const { list } = await mountUp();
    setUnheld({ [KEY]: true });
    scrollTo(list, 700);
    expect(following(list)).toBe("off");
    setUnheld({});
    expect(following(list)).toBe("on");
    expect(readingAtTailKey()).toBe(KEY);
  });

  it("learning it while up arms nothing", async () => {
    const { list } = await mountUp();
    setUnheld({ [KEY]: true });
    setUnheld({});
    expect(following(list)).toBe("off");
  });

  it("an overlay that closes over the bottom of the held rows does not arm it", async () => {
    const { list } = await mountUp();
    setUnheld({ [KEY]: true });
    scrollTo(list, 700);
    pushOverlay(null);
    await frames(3);
    popOverlay(null);
    await frames(3);
    expect(following(list)).toBe("off");
    expect(readingAtTailKey()).toBeNull();
  });

  it("an own send brings the tail back, and only when it is missing", async () => {
    const { list } = await mountUp();
    pushOwnSendSubmitted(KEY);
    expect(returnToTailSpy).not.toHaveBeenCalled();
    setUnheld({ [KEY]: true });
    pushOwnSendSubmitted(KEY);
    expect(returnToTailSpy).toHaveBeenCalledWith("freenode", "#grappa");
    expect(following(list)).toBe("on");
  });

  it("the way to the bottom waits for the newest rows before it calls them read", async () => {
    const { list } = await mountUp();
    setUnheld({ [KEY]: true });
    let land = (): void => {};
    returnToTailSpy.mockImplementation(
      () =>
        new Promise((resolve) => {
          land = () => {
            batch(() => {
              setScrollback({ [KEY]: rowsUpTo(30).slice(15) });
              setUnheld({});
            });
            resolve(true);
          };
        }),
    );
    requestScrollToBottom();
    await frames(2);
    expect(mockSetCursorIfAdvances).not.toHaveBeenCalled();
    land();
    await waitFor(() =>
      expect(mockSetCursorIfAdvances).toHaveBeenCalledWith("freenode", "#grappa", 30),
    );
    expect(following(list)).toBe("on");
    expect(list.scrollTop).toBe(15 * 100 - CLIENT);
  });

  it("a tail that does not come leaves the reader where they are, not following", async () => {
    const { list } = await mountUp();
    setUnheld({ [KEY]: true });
    returnToTailSpy.mockImplementation(() => Promise.resolve(false));
    requestScrollToBottom();
    await frames(3);
    expect(returnToTailSpy).toHaveBeenCalledTimes(1);
    expect(following(list)).toBe("off");
    expect(list.scrollTop).toBe(0);
    expect(mockSetCursorIfAdvances).not.toHaveBeenCalled();
  });

  it("a tail that comes after a window switch does not touch the new window", async () => {
    setScrollback({ [KEY]: rowsUpTo(10), "freenode #other": rowsUpTo(4) });
    const [name, setName] = createSignal("#grappa");
    render(() => <ScrollbackPane networkSlug="freenode" channelName={name()} kind="channel" />);
    await frames(40);
    // The key change stops any smooth scroll with it; jsdom has none.
    (screen.getByTestId("scrollback") as HTMLDivElement).scrollTo = vi.fn();
    setUnheld({ [KEY]: true });
    let resolve: (ok: boolean) => void = () => {};
    returnToTailSpy.mockImplementation(() => new Promise((r) => (resolve = r)));
    requestScrollToBottom();
    setName("#other");
    await frames(3);
    mockSetCursorIfAdvances.mockClear();
    setUnheld({});
    resolve(true);
    await Promise.resolve();
    await Promise.resolve();
    expect(mockSetCursorIfAdvances).not.toHaveBeenCalled();
  });

  it("tells the store which row the reader is on, and only while they are up", async () => {
    const { list, unmount } = await mountUp();
    expect(readerRow(KEY)).toBe(3);
    expect(readerRow("freenode #other" as ChannelKey)).toBeNull();
    scrollTo(list, 700);
    expect(following(list)).toBe("on");
    expect(readerRow(KEY)).toBeNull();
    scrollTo(list, 200);
    expect(readerRow(KEY)).toBe(5);
    unmount();
    expect(readerRow(KEY)).toBeNull();
  });

  it("an encrypted window, which shares the key of the plain query, says nothing", async () => {
    setScrollback({ [KEY]: rowsUpTo(10) });
    render(() => (
      <SourcedPane
        networkSlug="freenode"
        channelName="#grappa"
        kind="query"
        source={{ ...grappaScrollback, history: null }}
      />
    ));
    const list = screen.getByTestId("scrollback") as HTMLDivElement;
    Object.defineProperty(list, "clientHeight", { value: CLIENT, configurable: true });
    Object.defineProperty(list, "scrollHeight", { value: 1000, configurable: true });
    Object.defineProperty(list, "scrollTop", { value: 700, writable: true, configurable: true });
    await frames(40);
    scrollTo(list, 700);
    scrollTo(list, 0);
    expect(following(list)).toBe("off");
    expect(readerRow(KEY)).toBeNull();
  });
});
