import { fireEvent, render, screen, waitFor } from "@solidjs/testing-library";
import { createSignal, type JSX } from "solid-js";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { closeAudio, playAudio } from "../lib/audioPlayer";
import { setShowBottomBar } from "../lib/showBottomBar";
import { encryptedWindowName, LIST_WINDOW_NAME } from "../lib/windowKinds";
import { nestedRuleBodies } from "./helpers/themeCss";
import { swipeHorizontally } from "./helpers/touchEvents";

// #500 — RailActions collapsed every rail affordance behind ONE launcher, so a
// rail action is reachable only after the launcher is tapped. Open it before
// reaching any action; the menu buttons render synchronously (Solid <Show>), so
// both screen- and container-scoped queries find them afterwards. This mirrors
// the e2e contract (open launcher, THEN assert reachable) — the Shell-level
// wiring these tests pin is proven THROUGH the real collapse, not around it.
// #1040 — on the home window the rail is expanded in flow and there is no
// launcher to click, so the contract is "the actions are reachable", not "tap
// the door". Keyed on the MENU being rendered, not on the kind: a channel
// window whose launcher went missing still fails loudly here.
function openRailMenu(): void {
  if (document.querySelector(".rail-actions-menu") !== null) return;
  fireEvent.click(screen.getByTestId("rail-actions-launcher"));
}

// UX-4 bucket N (2026-05-19) — selection mock must use a REAL Solid
// signal so Shell's reactive `<Show when={sel.kind === "admin" && isAdmin()}>`
// re-runs when tests flip selection via `setSelectedChannel`. The
// pre-bucket plain-object getter pattern stored the new value but
// never notified consumers — fine for tests that only assert
// `setSelectedChannel was called`, but bucket N's pane-mount test
// chains "click → setSelectedChannel(admin) → Show flips → AdminPane
// mounts in DOM" and needs end-to-end reactivity. A real signal
// trivially also satisfies the `.toHaveBeenCalledWith` style tests
// since `setSelectedChannelMock` still wraps the setter.
const selectionState = vi.hoisted(() => {
  // Lazy-init the signal inside the first accessor call — `vi.hoisted`
  // runs before vitest's solid-js plugin has fully primed Solid's
  // dispose-owner stack, so creating the signal at hoist-time would
  // log "createSignal called without owner". Tests reset the signal
  // in beforeEach via `setSelSig(null)`.
  let sig:
    | [
        () => { networkSlug: string; channelName: string; kind: string } | null,
        (
          v: { networkSlug: string; channelName: string; kind: string } | null,
        ) => { networkSlug: string; channelName: string; kind: string } | null,
      ]
    | null = null;
  const ensure = () => {
    if (sig === null) {
      sig = createSignal<{ networkSlug: string; channelName: string; kind: string } | null>(null);
    }
    return sig;
  };
  return {
    selSig: () => ensure()[0](),
    setSelSig: (v: { networkSlug: string; channelName: string; kind: string } | null) => {
      ensure()[1](v);
    },
    setSelectedChannelMock: vi.fn(
      (v: { networkSlug: string; channelName: string; kind: string } | null) => {
        ensure()[1](v);
      },
    ),
  };
});

// Mutable isMobile ref so individual tests can flip to mobile mode.
//
// #1896 — a REAL Solid signal (lazy-init, same reason and shape as
// `userHolder` below), because the regime is no longer only a start-up
// condition: rotating a phone CROSSES the breakpoint mid-session, and a plain
// object stored the new value without notifying the `<Show when={isMobile()}>`
// that switches the two shells. Every pre-#1896 site assigns `.value` before
// its `render(() => <Shell />)` (measured: 40 assignments, 0 after a render),
// so making it notify changes nothing for them and is the only way to mount a
// shell and then rotate it.
const mobileState = vi.hoisted(() => {
  let sig: [() => boolean, (v: boolean) => boolean] | null = null;
  const ensure = () => {
    if (sig === null) sig = createSignal<boolean>(false);
    return sig;
  };
  return {
    get value() {
      return ensure()[0]();
    },
    set value(v: boolean) {
      ensure()[1](v);
    },
  };
});
// UX-4 bucket M (2026-05-19) — bearer state for the post-login bootstrap
// effect that loads the upload-TTL preference. Default null = no token
// yet; tests that exercise the bootstrap set it before mount.
const tokenHolder = vi.hoisted(() => ({ value: null as string | null }));

// M-cluster M-7 — mutable me holder. Default is a non-admin user so
// the existing pre-M-7 tests pass unchanged (no admin entry rendered,
// no admin pane mounted). M-7 tests below flip is_admin to true.
//
// UX-4 bucket N (2026-05-19) — like selectionState, this is now a real
// Solid signal so the demote-mid-session test can flip is_admin and
// observe Shell's reactive demote effect redirect selection.
const userHolder = vi.hoisted(() => {
  type Me =
    | { kind: "user"; id: string; name: string; is_admin: boolean; inserted_at: string }
    | { kind: "visitor"; id: string; nick: string; network_slug: string; expires_at: string }
    | null;
  let sig: [() => Me, (v: Me) => Me] | null = null;
  const ensure = () => {
    if (sig === null) {
      sig = createSignal<Me>({
        kind: "user",
        id: "u1",
        name: "vjt",
        is_admin: false,
        inserted_at: "x",
      });
    }
    return sig;
  };
  return {
    get current() {
      return ensure()[0]();
    },
    set current(v: Me) {
      ensure()[1](v);
    },
  };
});

// #187 — mutable channelsBySlug so the reactive cold-load restore arm can be
// exercised for a channel that lands AFTER the first resource resolve (the
// visitor-refresh-under-load race). Real Solid signal (lazy-init, same reason
// as userHolder) so a mid-test mutation notifies Shell's restore effect.
const channelsHolder = vi.hoisted(() => {
  type Chans = Record<string, Array<{ name: string; joined: boolean; source: string }>>;
  const DEFAULT: Chans = {
    freenode: [
      { name: "#a", joined: true, source: "autojoin" },
      { name: "#b", joined: true, source: "autojoin" },
    ],
  };
  let sig: [() => Chans, (v: Chans) => Chans] | null = null;
  const ensure = () => {
    if (sig === null) sig = createSignal<Chans>(DEFAULT);
    return sig;
  };
  return {
    DEFAULT,
    get current() {
      return ensure()[0]();
    },
    set current(v: Chans) {
      ensure()[1](v);
    },
  };
});

// issue 1985 — the network `networkBySlug("freenode")` resolves to during a
// cold load. `null` (the default) reproduces the pre-1985 mock, which returned
// `undefined` for every slug. Plain holder, not a signal: the restore gate
// latches on the first pass, so no test needs it to notify mid-render.
const networkHolder = vi.hoisted(() => ({
  value: null as { kind: string; id: number; slug: string; connection_state: string } | null,
}));

vi.mock("@solidjs/router", () => ({
  useNavigate: () => vi.fn(),
}));

vi.mock("../lib/networks", () => ({
  // #1861 — casemappingForSlug (lib/casemapping.ts) resolves the fold
  // through this map, so the mock has to carry it.
  networkIdBySlug: () => undefined,
  networks: () => [{ id: 1, slug: "freenode", nick: "vjt", inserted_at: "", updated_at: "" }],
  channelsBySlug: () => channelsHolder.current,
  user: () => userHolder.current,
  // UX-4 bucket N — Shell.tsx imports `isAdmin` from networks.ts as
  // single source of truth (hoisted from Shell + SettingsDrawer +
  // Sidebar). Mirror the live impl so tests that flip is_admin on the
  // userHolder propagate through the predicate.
  isAdmin: () => {
    const u = userHolder.current;
    return u?.kind === "user" && u.is_admin === true;
  },
  // issue 1985 — the cold-load restore gate asks whether the saved window's
  // network is parked. Default `undefined` keeps every pre-1985 test on the
  // behaviour it was written against (no network → not parked → restore
  // proceeds); the 1985 tests opt in by setting the holder.
  networkBySlug: (slug: string) =>
    slug === "freenode" ? (networkHolder.value ?? undefined) : undefined,
}));

// #606 — RailContext's query context auto-fetches WHOIS on select via
// railWhois. Shell's integration tests cover LAYOUT, not that fetch (railWhois
// + RailContext own it), so stub it to a no-op — otherwise the real store
// hits networkIdBySlug (not on this file's networks mock) and pushWhois.
// issue 2430 — the encrypted pane as a bare input: what the tests below ask
// is whether Shell gives each encrypted window a pane of its own, and an
// uncontrolled input keeps whatever was typed in it for as long as it lives.
// issue 2485 — and what Shell hands it: the two doors it hosts on mobile, and
// what happens when its emoji comparison's dialog opens (a stub button stands
// in for the dialog opening).
vi.mock("../EncryptedChatPane", async () => {
  const { Show } = await import("solid-js");
  return {
    default: (props: {
      networkSlug: string;
      nick: string;
      windowsOpener: JSX.Element;
      railOpener: JSX.Element;
      onDialogOpen: (() => void) | null;
    }) => (
      <>
        <input data-testid="e2e-pane-stub" data-slug={props.networkSlug} data-nick={props.nick} />
        <div data-testid="e2e-pane-stub-bar">
          {props.windowsOpener}
          {props.railOpener}
        </div>
        <Show when={props.onDialogOpen}>
          {(open) => (
            <button type="button" data-testid="e2e-pane-stub-dialog" onClick={() => open()()} />
          )}
        </Show>
      </>
    ),
  };
});

vi.mock("../lib/railWhois", () => ({
  requestRailWhois: () => {},
  railWhoisFor: () => undefined,
}));

vi.mock("../lib/selection", () => ({
  selectedChannel: () => selectionState.selSig(),
  setSelectedChannel: selectionState.setSelectedChannelMock,
  // #243 — Shell mounts the REAL Sidebar + BottomBar, whose handleClick now
  // calls isActiveSelection. A full-replacement mock MUST export every
  // symbol the children import or a future test that clicks a real row
  // throws (the #228 gate gap). Default false: no Shell test exercises the
  // re-tap-to-jump branch.
  isActiveSelection: () => false,
  unreadCounts: () => ({}),
  messagesUnread: () => ({}),
  eventsUnread: () => ({}),
  applySeedEnvelope: vi.fn(),
  // issue 2512 — grappa's source (`lib/scrollbackSource.ts`) hands the pane
  // the read cursor's forward-only setter.
  setCursorIfAdvances: vi.fn(),
}));

vi.mock("../lib/scrollback", () => ({
  scrollbackByChannel: () => ({}),
  appendToScrollback: vi.fn(),
  loadInitialScrollback: vi.fn(),
  loadMore: vi.fn(),
  loadNewer: vi.fn(),
  sendMessage: vi.fn(),
  lastOwnSend: () => null,
  // #580 — ScrollbackPane (rendered by Shell) now reads this submit-time
  // send signal via `on(ownSendSubmitted, …)` at component creation; the
  // mock must export it or `on(undefined, …)` throws "deps is not a function"
  // and crashes every Shell render test. Static null is enough — Shell tests
  // don't exercise the send-snap (that's ScrollbackPane.test.tsx + the e2e).
  ownSendSubmitted: () => null,
  // #693 — ScrollbackPane reads the far-behind record to decide between the
  // in-pane divider and the jump-back boundary row. Empty map = an ordinary
  // contiguous pane, which is what every Shell render test wants; the
  // far-behind rendering itself is pinned in ScrollbackPane.test.tsx.
  farBehindByChannel: () => ({}),
  // #1094 — ScrollbackPane renders its older-page loading affordance from
  // this. Static false: no Shell test drives a scroll-to-top fetch, and the
  // affordance itself is pinned in ScrollbackPane.test.tsx.
  isLoadingOlder: () => false,
  jumpToUnread: vi.fn(() => Promise.resolve(true)),
  dismissFarBehind: vi.fn(),
  // issue 2512 — grappa's source (`lib/scrollbackSource.ts`, which Shell hands
  // the pane) names every verb the pane can reach, these two among them.
  refreshScrollback: vi.fn(() => Promise.resolve()),
  jumpToMessage: vi.fn(() => Promise.resolve(false)),
  // issue 2803 — same reason.
  tailUnheld: () => false,
  returnToTail: vi.fn(() => Promise.resolve(true)),
}));

vi.mock("../lib/members", () => ({
  membersByChannel: () => ({}),
  applyPresenceEvent: vi.fn(),
  seedFromTest: vi.fn(),
  // UX-4 bucket J: MembersPane imports `sortMembers`; the mock must
  // expose it so Shell render tests (which mount MembersPane) don't
  // throw "No 'sortMembers' export". Identity sort is fine here — none
  // of the Shell tests assert member order.
  sortMembers: <T,>(list: T[]) => list,
}));

// Only the STORE half is faked; the pure helpers come through
// `importOriginal` (CLAUDE.md: use production code in tests, never
// re-implement logic — the same shape TopicBar.test.tsx uses). A literal
// factory here was a partial that LIED about the module's surface: every
// helper TopicBar picks up later arrives `undefined` and takes the whole
// Shell tree down at render, which is how #1505's `hasNoTopic` broke 29
// tests in a file that has nothing to do with topics. `compactModeString`
// was already being re-implemented inline for the same reason.
vi.mock("../lib/channelTopic", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/channelTopic")>()),
  topicByChannel: () => ({}),
  modesByChannel: () => ({}),
  seedTopic: vi.fn(),
  seedModes: vi.fn(),
  dropChannelTopicState: vi.fn(),
}));

vi.mock("../lib/mentions", () => ({
  mentionCounts: () => ({}),
  setServerMention: vi.fn(),
}));

vi.mock("../lib/compose", () => ({
  getDraft: () => "",
  setDraft: vi.fn(),
  submit: vi.fn(),
  recallPrev: vi.fn(),
  recallNext: vi.fn(),
  tabComplete: vi.fn(),
  // #737 — ComposeBox reads the per-window paced-drain lock for its readOnly.
  isDraining: () => false,
  // #904 — …and the one-deep send queue's in-flight + full signals, for the
  // send-button spinner and the queue-full refusal.
  isSending: () => false,
  isQueueFull: () => false,
  // issue 2584 — the `/` menu reads the compose door's command cycle.
  commandCycle: () => null,
}));

vi.mock("../lib/theme", () => ({
  isMobile: () => mobileState.value,
  // #358 — customTheme's apply effect reads this; a constant is enough here
  // (these tests don't exercise day/night switching).
  prefersDark: () => false,
  // issue 2161 — FALSE, and the constant is the point: every claim in the
  // #1766 block below is about the PREFERENCE, and below the narrow-pane
  // threshold the preference is overridden and the bar is in flow whatever it
  // says. A `true` here would turn those tests into assertions about the
  // override with #1766's names on them. The threshold itself is measured in
  // `windowBarInFlow.test.ts`, which drives a real `matchMedia` rather than
  // stubbing the signal away.
  isNarrowPane: () => false,
}));

// Spread the real auth module (importOriginal — same pattern the
// uploadOrchestrator mock below uses) so the pure `isPersistentIdentity`
// predicate resolves for real: #477 routes the detach gate + the
// quit path through it, and Shell renders SettingsDrawer, so a bare factory
// mock lacking that export crashes the drawer the moment Shell mounts it.
// Only the side-effecting exports are stubbed.
vi.mock("../lib/auth", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/auth")>()),
  logout: vi.fn().mockResolvedValue(undefined),
  token: () => tokenHolder.value,
  // Visitor session-sharing — SettingsDrawer reads `getSubject()` to
  // gate the share-session entry visibility (visitor-only). Shell.test
  // doesn't care about the entry, but if the mock doesn't expose
  // `getSubject` the drawer crashes the moment Shell renders it.
  getSubject: () => null,
}));

// UX-4 bucket M (2026-05-19) — Shell.tsx's bootstrap effect calls
// loadUploadTtlSeconds when both token + /me have resolved. Mock so
// the test doesn't hit the network; specific tests assert against the
// mock to verify the bootstrap fired exactly once. Use importOriginal
// so PrivacyModal (transitively imported by Shell) still finds its
// `privacyModalState` etc. exports.
vi.mock("../lib/uploadOrchestrator", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../lib/uploadOrchestrator")>();
  return {
    ...actual,
    loadUploadTtlSeconds: vi.fn(async () => {}),
  };
});

vi.mock("../lib/queryWindows", () => ({
  queryWindowsByNetwork: () => ({}),
  closeQueryWindowState: vi.fn(),
  openQueryWindowState: vi.fn(),
  setQueryWindowsByNetwork: vi.fn(),
}));

vi.mock("../lib/mentionsWindow", () => ({
  mentionsBundleBySlug: () => ({
    freenode: {
      network_slug: "freenode",
      away_started_at: "2026-05-05T10:00:00.000Z",
      away_ended_at: "2026-05-05T10:30:00.000Z",
      away_reason: "lunch",
      messages: [
        {
          server_time: 1_746_442_200_000,
          channel: "#grappa",
          sender: "alice",
          body: "hey vjt",
          kind: "privmsg",
        },
      ],
    },
  }),
}));

vi.mock("../lib/readCursor", () => ({
  // CP29 R-4: Shell.tsx no longer imports readCursor (the mention-click
  // cursor-rewind hack was dropped — the new id-based server cursor model
  // can't express "rewind to just before an arbitrary timestamp"; the
  // MentionsBundle wire shape doesn't even carry message ids). Module
  // mock kept as a no-op so any transitive import (e.g. via networks.ts
  // hydrating /me) doesn't trigger the real localStorage purge inside
  // jsdom.
  getReadCursor: vi.fn(() => null),
  applyMeEnvelope: vi.fn(),
  applyJoinReply: vi.fn(),
  applyReadCursorSet: vi.fn(),
  setReadCursor: vi.fn().mockResolvedValue(undefined),
  clearReadCursors: vi.fn(),
}));

// M-cluster M-8 / #1157 — AdminPane transitively imports the default
// admin tab, which fires admin REST calls onMount. Mock the inner tab
// so the Shell-level admin-pane lifecycle tests (M-7) don't need to
// know about admin REST surfaces; that tab has its own dedicated
// vitest + Playwright suite.
//
// It is AdminSessionsTab since the Visitors tab merged into it. The
// mock has to stay pointed at whichever tab AdminPane mounts by
// default: this file mocks `../lib/api` wholesale, so a real admin tab
// reaching for an export the mock omits fails the SUITE, not a test.
vi.mock("../AdminSessionsTab", () => ({
  default: () => <div data-testid="admin-sessions-tab-mock">sessions-tab</div>,
}));

vi.mock("../lib/api", () => ({
  postPart: vi.fn().mockResolvedValue(undefined),
  // #211 phase 7 — a visitor has no identity-wide nick; production
  // displayNick returns the "Visitor" label for the visitor branch.
  displayNick: (me: { kind: "user" | "visitor"; name?: string }) =>
    me.kind === "user" ? (me.name ?? "") : "Visitor",
  // Per-network IRC nick — #211 phase 7 subject-agnostic; mirror production.
  ownNickForNetwork: (
    net: { slug: string; nick?: string },
    me: { kind: "user" | "visitor" } | null | undefined,
  ) => {
    if (me == null) return null;
    return net.nick ?? null;
  },
  // 2026-06-01 (unread-badges-from-cursor cluster, bucket B2):
  // selection.ts now imports isContentKind from api.ts for the badge
  // memo derivation. Any test importing selection (directly or
  // transitively) needs the classifier in its api mock.
  isContentKind: (k: string) => k === "privmsg" || k === "notice" || k === "action",
  // #228 — SettingsDrawer's vhost view runs loadVhostSettings on mount and its
  // catch does `err instanceof ApiError`; production ../lib/api DOES export both
  // ApiError and getVhostSettings, so the full-replacement mock must too
  // (realistic-mock rule). Mirrors SettingsDrawer.test.tsx. Without ApiError the
  // `instanceof` throws an unhandled rejection during Shell mount; getVhostSettings
  // resolves null so the load path no-ops (view stays hidden).
  ApiError: class ApiError extends Error {},
  getVhostSettings: vi.fn().mockResolvedValue(null),
  // #215 — Shell mounts the real AdminPane, which transitively imports the
  // real AdminSessionLogTab (its onMount would call adminListSessionLog).
  // The session_log tab is not the default-active tab so the call never
  // fires in these Shell tests, but a full-replacement api mock must export
  // every symbol the mounted tree imports (the #228-class gap) — resolve to
  // an empty snapshot so the fetch path is a benign no-op if it ever runs.
  adminListSessionLog: vi.fn().mockResolvedValue([]),
}));

// Only the composite-key pair is stubbed (identity, not folding — the
// fixtures key on raw names). `canonicalChannel` stays REAL via importActual:
// the #1018 mute lookup folds through it inside `activeWindows`, and a
// hand-rolled stand-in here would be this suite re-implementing production's
// fold.
vi.mock("../lib/channelKey", async () => {
  const actual = await vi.importActual<typeof import("../lib/channelKey")>("../lib/channelKey");
  return {
    ...actual,
    channelKey: (slug: string, name: string) => `${slug} ${name}`,
    decodeChannelKey: (key: string) => {
      const sep = key.indexOf(" ");
      if (sep < 0) return null;
      return { slug: key.slice(0, sep), name: key.slice(sep + 1) };
    },
  };
});

// windowState — Shell + TopicBar gate the members aside / hamburger /
// nick count on the joined-channel predicate. Default to "joined for
// any channel" so existing tests that select a channel see the
// joined-state UI; suppression branches (DM/server/non-joined) are
// covered explicitly below. Sidebar also imports
// `windowStateByChannel` to drive its greyed/synthetic-row treatment;
// `windowStateMap` is mutable per-test so the /names UX cluster N-3
// auto-select-first-joined-channel effect can be exercised.
const mockWindowIsJoined = vi.fn((_key: string) => true);
const windowStateMap = vi.hoisted(() => ({
  current: {} as Record<string, "pending" | "joined" | "failed" | "kicked" | "parked">,
}));
vi.mock("../lib/windowState", () => ({
  windowStateByChannel: () => windowStateMap.current,
  windowFailureByChannel: () => ({}),
  windowKickedMetaByChannel: () => ({}),
  invitedByChannel: () => ({}),
  // #902 — Shell mounts ErrorBanners, whose registry derives an invite entry
  // per invited window off this projection. Empty here: these are layout
  // tests, and the invite banner has its own coverage in errorBanners.test.
  invitedWindows: () => [],
  windowIsJoined: (key: string) => mockWindowIsJoined(key),
  isActiveChannelJoined: () => {
    const sel = selectionState.selSig();
    if (sel === null) return false;
    if (sel.kind !== "channel") return false;
    return mockWindowIsJoined(`${sel.networkSlug} ${sel.channelName}`);
  },
}));

// #187 — real (un-mocked) focus-persistence writer, used to seed the
// last-focused slot the way production does (keyed on the subject id).
import { saveLastFocused } from "../lib/lastFocusedChannel";
// #608 — real (un-mocked) overlay refcount: the leak-regression tests below
// assert Shell's members-drawer + admin-pane locks do not strand it.
import { overlayCount, __resetForTest as resetOverlay } from "../lib/overlayScrollLock";
import Shell from "../Shell";

beforeEach(async () => {
  vi.clearAllMocks();
  // UX-4 bucket M (2026-05-19) — vi.fn inside vi.mock factory isn't
  // always reset by clearAllMocks; clear explicitly so test-3's
  // "not called" assertion isn't poisoned by test-1's call.
  const orch = await import("../lib/uploadOrchestrator");
  vi.mocked(orch.loadUploadTtlSeconds).mockClear();
  selectionState.setSelSig(null);
  mobileState.value = false;
  mockWindowIsJoined.mockReturnValue(true);
  windowStateMap.current = {};
  // #187 — drop any last-focused slot a prior test persisted so an id
  // collision can't bleed a saved window into an unrelated test.
  for (const k of Object.keys(localStorage)) {
    if (k.startsWith("cic.lastFocusedChannel")) localStorage.removeItem(k);
  }
  // #187 default — full channel list present. Late-arrival test mutates it.
  channelsHolder.current = channelsHolder.DEFAULT;
  // M-7 default — non-admin user. M-7 tests below opt in via mutation.
  userHolder.current = { kind: "user", id: "u1", name: "vjt", is_admin: false, inserted_at: "x" };
  // UX-4 bucket M default — no token unless a test opts in.
  tokenHolder.value = null;
  // issue 1985 default — no resolvable network, i.e. the pre-1985 mock.
  networkHolder.value = null;
});

describe("Shell — three-pane integration", () => {
  it("renders sidebar + main + members aside", () => {
    const { container } = render(() => <Shell />);
    expect(container.querySelector(".shell-sidebar")).toBeTruthy();
    expect(container.querySelector(".shell-main")).toBeTruthy();
    expect(container.querySelector(".shell-members")).toBeTruthy();
  });

  it("UX-4 B / N — cold-load synchronously lands on the home pane (no 'select a channel' fallback)", async () => {
    // Pre-UX-4-N this test asserted the empty-state fallback was
    // visible. That was an artefact of the broken Shell-test mock:
    // the old plain-object selectionState updated `.current` on
    // setSelectedChannel but did NOT notify Solid consumers, so the
    // bucket B cold-load auto-select call landed silently and the
    // fallback Show stayed true. UX-4 bucket N's pane-mount work
    // required upgrading the mock to a real Solid signal — which
    // surfaces the actual contract: cold-load synchronously lands on
    // home for every identity (visitor + registered), and the
    // fallback path is unreachable in practice. Pre-UX-4 the empty-
    // state fallback IS still rendered briefly before /me resolves;
    // here userHolder is seeded synchronously so the effect fires on
    // the first reactive tick.
    render(() => <Shell />);
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$home",
        channelName: "$home",
        kind: "home",
      });
    });
    // home pane is rendered, no "select a channel" fallback.
    expect(screen.queryByText(/select a channel/i)).toBeNull();
  });

  it("/names UX cluster N-3 — auto-selects first joined channel on cold load when nothing is selected", async () => {
    // UX-4 bucket B (2026-05-18) REPLACED this behavior: cold-load now
    // defaults to the `$home` window regardless of whether any channels
    // have reached `:joined`. The N-3 first-joined-channel selection is
    // superseded — operators wanting a specific channel click in the
    // sidebar, and the home pane itself is the new "landing window."
    //
    // Test rewritten to assert the new contract: cold-load lands on
    // home, NOT on the first joined channel.
    windowStateMap.current = { "freenode #a": "joined", "freenode #b": "joined" };
    render(() => <Shell />);
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$home",
        channelName: "$home",
        kind: "home",
      });
    });
  });

  it("UX-4 B — cold-load defaults to home even when no channel has reached :joined", async () => {
    // UX-4 B replacement for the prior N-3 "do nothing if no joined
    // channels" test. The new contract: cold-load ALWAYS lands on home,
    // independent of channel state. The empty-stub "select a channel"
    // fallback is no longer the cold-load endpoint.
    windowStateMap.current = { "freenode #a": "pending", "freenode #b": "pending" };
    render(() => <Shell />);
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$home",
        channelName: "$home",
        kind: "home",
      });
    });
  });

  it("#187 — VISITOR restores its last-focused channel on cold load (not home)", async () => {
    // #187: last-open-window restore must cover the VISITOR user class,
    // not only registered users. A visitor's `/me` id is a stable UUID
    // (resolved from the persisted grappa-token), so it keys the SAME
    // `cic.lastFocusedChannel.<id>` slot the focus-write already fills
    // for every subject. On refresh/reopen the visitor must land back on
    // their last channel — not the $home default. Pre-fix Shell gated
    // the restore on `m.kind === "user"`, stranding visitors on home.
    userHolder.current = {
      kind: "visitor",
      id: "v187",
      nick: "guest",
      network_slug: "freenode",
      expires_at: "x",
    };
    // Seed via the production writer (keyed on the same id) — no
    // hardcoded storage key / JSON shape.
    saveLastFocused("v187", {
      networkSlug: "freenode",
      channelName: "#b",
      kind: "channel",
    });
    render(() => <Shell />);
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "freenode",
        channelName: "#b",
        kind: "channel",
      });
    });
    // Must NOT fall back to the home default for a visitor.
    expect(selectionState.setSelectedChannelMock).not.toHaveBeenCalledWith({
      networkSlug: "$home",
      channelName: "$home",
      kind: "home",
    });
  });

  it("#187 — restore overrides the provisional $home when the saved channel arrives LATE", async () => {
    // The visitor-refresh-under-load race: the bouncer session survives the
    // reload but `/channels` can snapshot mid-reconnect WITHOUT the saved
    // channel, which then arrives a beat later via a refetch. A decide-once
    // arm latches $home before it and strands the visitor. The reactive arm
    // must land $home PROVISIONALLY, then override it to the saved channel
    // when it appears.
    userHolder.current = {
      kind: "visitor",
      id: "v187late",
      nick: "guest",
      network_slug: "freenode",
      expires_at: "x",
    };
    saveLastFocused("v187late", {
      networkSlug: "freenode",
      channelName: "#b",
      kind: "channel",
    });
    // First /channels snapshot does NOT yet include #b (mid-reconnect).
    channelsHolder.current = { freenode: [] };

    render(() => <Shell />);

    // Provisional landing: $home (never a blank screen while we wait).
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$home",
        channelName: "$home",
        kind: "home",
      });
    });

    // The saved channel now lands via a later refetch.
    channelsHolder.current = channelsHolder.DEFAULT;

    // Reactive restore overrides the provisional $home → #b is selected.
    // (A decide-once arm would have disarmed after $home and never fire this.)
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "freenode",
        channelName: "#b",
        kind: "channel",
      });
    });
  });

  it("issue 1985 — a saved window under a PARKED network lands on home, not on the window", async () => {
    // The orphan the disappearance would otherwise leave: bucket D's park
    // redirect in selection.ts is transition-only (`prev === undefined` skips
    // the first observation), and a cold load has no previous value to
    // transition from — so nothing walked the selection back, and the pane
    // would have rendered a window the sidebar no longer draws a row for.
    // vjt's ruling (2026-09-08): redirect to home.
    networkHolder.value = { kind: "user", id: 1, slug: "freenode", connection_state: "parked" };
    saveLastFocused("u1", {
      networkSlug: "freenode",
      channelName: "#b",
      kind: "channel",
    });

    render(() => <Shell />);

    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$home",
        channelName: "$home",
        kind: "home",
      });
    });
    // #b IS in channelsBySlug — the restore would have fired without the gate,
    // which is what makes this an assertion about the gate and not about a
    // missing channel.
    expect(selectionState.setSelectedChannelMock).not.toHaveBeenCalledWith({
      networkSlug: "freenode",
      channelName: "#b",
      kind: "channel",
    });
  });

  it("issue 1985 — home is TERMINAL: the network reconnecting does not yank focus back", async () => {
    // The gate latches instead of re-attempting. A non-latching gate would
    // re-run on the next resource update and pull the operator off home the
    // moment they hit [Reconnect] on `$home` — a delayed jump nobody asked
    // for, and not what "redirect to home" says.
    networkHolder.value = { kind: "user", id: 1, slug: "freenode", connection_state: "parked" };
    saveLastFocused("u1", {
      networkSlug: "freenode",
      channelName: "#b",
      kind: "channel",
    });

    render(() => <Shell />);
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$home",
        channelName: "$home",
        kind: "home",
      });
    });

    // The network comes back and the channel list refetches.
    networkHolder.value = { kind: "user", id: 1, slug: "freenode", connection_state: "connected" };
    channelsHolder.current = { freenode: [{ name: "#b", joined: true, source: "autojoin" }] };
    await Promise.resolve();

    expect(selectionState.setSelectedChannelMock).not.toHaveBeenCalledWith({
      networkSlug: "freenode",
      channelName: "#b",
      kind: "channel",
    });
  });

  it("issue 1985 — a saved window under a FAILED network still restores (parked only)", async () => {
    // The mutation in the other direction. A failed network keeps its greyed
    // sidebar row, so its saved window still has somewhere to be — the ruling
    // is about `parked`, and generalising it to "any non-connected state"
    // would silently take `failed` and `failing` with it.
    networkHolder.value = { kind: "user", id: 1, slug: "freenode", connection_state: "failed" };
    saveLastFocused("u1", {
      networkSlug: "freenode",
      channelName: "#b",
      kind: "channel",
    });

    render(() => <Shell />);

    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "freenode",
        channelName: "#b",
        kind: "channel",
      });
    });
  });

  it("/names UX cluster N-3 — does NOT override an existing selection", () => {
    // Operator has already picked a channel (via sidebar click or via
    // a prior auto-select that still holds). Even when more joined
    // channels exist, the effect must not re-fire and override.
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#b", kind: "channel" });
    windowStateMap.current = { "freenode #a": "joined", "freenode #b": "joined" };
    render(() => <Shell />);
    expect(selectionState.setSelectedChannelMock).not.toHaveBeenCalled();
  });

  it("renders TopicBar + ScrollbackPane + ComposeBox once a channel is selected", async () => {
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    render(() => <Shell />);
    await waitFor(() => {
      expect(screen.getByLabelText(/open members sidebar/i)).toBeInTheDocument();
    });
    expect(screen.getByPlaceholderText(/message #a/i)).toBeInTheDocument();
  });

  it("does NOT render TopicBar when the synthetic :server window is selected (channel-only per spec #20)", async () => {
    selectionState.setSelSig({ networkSlug: "freenode", channelName: ":server", kind: "server" });
    const { container } = render(() => <Shell />);
    // ScrollbackPane still renders (server window has its own scrollback).
    // CP13 S9 — ComposeBox now DOES render on $server (slash-only gate
    // enforced inside compose.ts), reverting the BUG 2d behavior.
    // TopicBar must NOT render — feature #20: channel-window-only.
    await waitFor(() => {
      expect(container.querySelector(".scrollback-pane")).toBeInTheDocument();
    });
    expect(container.querySelector(".topic-bar")).not.toBeInTheDocument();
    expect(container.querySelector(".compose-box")).toBeInTheDocument();
  });

  // CP13 S9: server window now accepts slash-commands via the regular
  // compose-box. Plain text is rejected inside compose.ts with a friendly
  // error. The compose-box itself must render on both desktop and mobile.
  it("CP13: compose-box IS rendered on desktop when server window is selected", async () => {
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "$server", kind: "server" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".scrollback-pane")).toBeInTheDocument();
    });
    expect(container.querySelector(".compose-box")).toBeInTheDocument();
  });

  it("does NOT render TopicBar when a query window is selected (channel-only per spec #20)", async () => {
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "alice", kind: "query" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".scrollback-pane")).toBeInTheDocument();
    });
    expect(container.querySelector(".topic-bar")).not.toBeInTheDocument();
  });

  it("Alt+1 selects the first flat channel via keybindings", async () => {
    render(() => <Shell />);
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "1", altKey: true }));
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "freenode",
        channelName: "#a",
        kind: "channel",
      });
    });
  });

  it("Alt+2 selects the second flat channel via keybindings", async () => {
    render(() => <Shell />);
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "2", altKey: true }));
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "freenode",
        channelName: "#b",
        kind: "channel",
      });
    });
  });

  it("UX-5 bucket A — Esc closes the members drawer (sidebar drawer dropped)", async () => {
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(screen.getByLabelText(/open members sidebar/i)).toBeInTheDocument();
    });
    // Open members drawer via TopicBar hamburger
    fireEvent.click(screen.getByLabelText(/open members sidebar/i));
    expect(container.querySelector(".shell-members")?.classList.contains("open")).toBe(true);
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape" }));
    await waitFor(() => {
      expect(container.querySelector(".shell-members")?.classList.contains("open")).toBe(false);
    });
  });

  it("clicking ⚙ opens SettingsDrawer (.open class)", async () => {
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    // #500 — the cog is behind the rail launcher; open it, then reach the cog.
    await waitFor(() => {
      expect(screen.getByTestId("rail-actions-launcher")).toBeInTheDocument();
    });
    openRailMenu();
    fireEvent.click(screen.getByLabelText(/open settings/i));
    expect(container.querySelector(".settings-drawer")?.classList.contains("open")).toBe(true);
  });

  it("cold-load lands on home, where the ⚙ settings button needs no launcher", () => {
    render(() => <Shell />);
    // Cold load lands on home synchronously (UX-4 B/N, asserted above), and
    // #1040 expands the rail there: settings must be reachable from every
    // window kind, and on THIS kind it is reachable with no interaction at all.
    // #500's launcher is the door for every other kind — its absence here is
    // the contract, not a gap.
    expect(screen.getByLabelText(/open settings/i)).toBeInTheDocument();
    expect(screen.queryByTestId("rail-actions-launcher")).toBeNull();
  });

  it("clicking the home rail's ⚙ opens the settings drawer", () => {
    const { container } = render(() => <Shell />);
    fireEvent.click(screen.getByLabelText(/open settings/i));
    const settings = container.querySelector(".settings-drawer");
    expect(settings?.classList.contains("open")).toBe(true);
  });

  // UX-5 bucket A (2026-05-19) — hamburger visibility matrix. Pre-
  // bucket Shell rendered a ShellChrome hamburger on both desktop +
  // mobile that duplicated TopicBar's members hamburger on mobile and
  // toggled a no-op `.open` class on desktop. Post-bucket: ZERO chrome
  // hamburgers on either branch; mobile members drawer lives in
  // TopicBar.tsx (channel-window-only).
  describe("UX-5 bucket A — hamburger visibility matrix", () => {
    it("desktop, no selection: 0 hamburgers (chrome hamburger dropped)", () => {
      mobileState.value = false;
      const { container } = render(() => <Shell />);
      expect(container.querySelectorAll(".shell-chrome-hamburger").length).toBe(0);
      expect(container.querySelectorAll(".topic-bar-hamburger").length).toBe(0);
      expect(screen.queryByLabelText(/open channel sidebar/i)).toBeNull();
    });

    it("desktop, channel selected: 0 chrome hamburgers, TopicBar hamburger in DOM (visibility gated by @media in e2e)", async () => {
      mobileState.value = false;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".topic-bar")).toBeInTheDocument();
      });
      expect(container.querySelectorAll(".shell-chrome-hamburger").length).toBe(0);
      // TopicBar's members hamburger always renders in the DOM for
      // joined channels; CSS @media gating handles desktop visibility.
      expect(container.querySelectorAll(".topic-bar-hamburger").length).toBe(1);
    });

    it("desktop, home selected: 0 hamburgers (no members surface)", async () => {
      mobileState.value = false;
      selectionState.setSelSig({ networkSlug: "$home", channelName: "$home", kind: "home" });
      const { container } = render(() => <Shell />);
      // #71 INC-2 — desktop has no ShellChrome row anymore; the permanent rail
      // is present on every desktop window, home included. #1040 — on home that
      // rail's always-present affordance is the EXPANDED action column (the
      // launcher is #500's door for the other kinds), so anchor the wait on it.
      await waitFor(() => {
        expect(container.querySelector(".shell-members .rail-actions-menu")).toBeInTheDocument();
      });
      expect(container.querySelectorAll(".shell-chrome-hamburger").length).toBe(0);
      expect(container.querySelectorAll(".topic-bar-hamburger").length).toBe(0);
    });
  });

  describe("members aside scope (joined-channel only)", () => {
    it("renders MembersPane inside .shell-members when a joined channel is selected", async () => {
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      mockWindowIsJoined.mockReturnValue(true);
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-members .members-pane")).toBeTruthy();
      });
    });

    it("does NOT render MembersPane when the active channel is not joined (parked/failed/kicked)", async () => {
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      mockWindowIsJoined.mockReturnValue(false);
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-main")).toBeTruthy();
      });
      expect(container.querySelector(".shell-members .members-pane")).toBeNull();
    });

    it("does NOT render MembersPane when a query (DM) window is selected", async () => {
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "alice", kind: "query" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-main")).toBeTruthy();
      });
      expect(container.querySelector(".shell-members .members-pane")).toBeNull();
    });

    it("does NOT render MembersPane when the server window is selected", async () => {
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "$server", kind: "server" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-main")).toBeTruthy();
      });
      expect(container.querySelector(".shell-members .members-pane")).toBeNull();
    });

    it("collapses the members grid column (.shell-no-members) when not joined", async () => {
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "alice", kind: "query" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell.shell-no-members")).toBeTruthy();
      });
    });

    it("does NOT add .shell-no-members when a joined channel is selected", async () => {
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      mockWindowIsJoined.mockReturnValue(true);
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-main")).toBeTruthy();
      });
      expect(container.querySelector(".shell.shell-no-members")).toBeNull();
    });
  });

  it("renders MentionsWindow (not ScrollbackPane) when kind === 'mentions'", async () => {
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "", kind: "mentions" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".mentions-window")).toBeInTheDocument();
    });
    expect(container.querySelector(".scrollback-pane")).not.toBeInTheDocument();
    expect(container.querySelector(".compose-box")).not.toBeInTheDocument();
    expect(container.querySelector(".topic-bar")).not.toBeInTheDocument();
  });

  it("C8.2: clicking a mentions row switches focus to the source channel (CP29 R-4: cursor rewind dropped)", async () => {
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "", kind: "mentions" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".mentions-window")).toBeInTheDocument();
    });
    const row = container.querySelector(".mentions-row");
    expect(row).toBeDefined();
    if (row) fireEvent.click(row);
    // Should navigate to the channel the mention came from.
    expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
      networkSlug: "freenode",
      channelName: "#grappa",
      kind: "channel",
    });
    // CP29 R-4: pre-flip the click set a localStorage cursor to
    // server_time-1 so ScrollbackPane scrolled to a marker just above
    // the clicked message. The new server-owned id-based cursor model
    // can't express that operation (no message id in MentionsBundle wire
    // shape; advance is forward-only). Drop documented in Shell.tsx;
    // restoring the UX requires extending MentionsBundle with ids and
    // threading a one-shot scroll-to verb — separate cluster.
  });
});

describe("Shell — mobile layout (isMobile = true)", () => {
  // C6.1: on mobile, shell-sidebar is NOT rendered in the DOM.
  // Channels live in the BottomBar; the left drawer goes away entirely.
  it("shell-sidebar is absent from the DOM on mobile", () => {
    mobileState.value = true;
    const { container } = render(() => <Shell />);
    expect(container.querySelector(".shell-sidebar")).toBeNull();
  });

  // #1041 — the two mobile drawers must never share the screen, and the
  // RIGHT-edge arm is where that is decided once the left one can be up. The
  // sidebar's backdrop is a CHILD of `.shell-mobile`, so a touch starting on it
  // bubbles to the edge listener and arms the right-edge arm with the left
  // drawer still on screen. vjt's ruling: honour the gesture (a pull toward the
  // members rail means "show me the members" — refusing it silently is the
  // surprising reading) and let honouring it RETIRE the sidebar, extending the
  // panel mutex the members opener already applies to settings + archive.
  //
  // The pre-state is asserted as `.open` (translateX(0)), not mere presence: a
  // sidebar parked off-screen would make the gesture act on nothing and the
  // guard could not fail. The post-state is asserted as element COUNT, the same
  // oracle the e2e spec uses for the deferred unmount.
  describe("#1041 — right-edge swipe while the left sidebar is on screen", () => {
    it("opens the members drawer AND retires the sidebar (never two drawers)", async () => {
      mobileState.value = true;
      const { container } = render(() => <Shell />);
      const shell = container.querySelector(".shell-mobile") as HTMLElement;

      swipeHorizontally(shell, 5, 200, 300);
      await waitFor(() => {
        expect(container.querySelector(".shell-sidebar.open")).not.toBeNull();
      });
      expect(container.querySelector(".shell-members.open")).toBeNull();

      // Start the second gesture on the sidebar's backdrop — the element
      // actually under the finger at the right edge while the drawer is up.
      const backdrop = container.querySelector(".shell-drawer-backdrop") as HTMLElement;
      swipeHorizontally(backdrop, window.innerWidth - 5, window.innerWidth - 200, 300);

      expect(container.querySelector(".shell-members.open")).not.toBeNull();
      await waitFor(() => {
        expect(container.querySelectorAll(".shell-sidebar").length).toBe(0);
      });
    });
  });

  // issue 2303 — the drawer is DESTROYED on close (#1041 keeps the unmount on
  // purpose: a mounted-but-hidden sidebar re-runs every subscription on every
  // message, and an `onScreen` gate is #782's failure mode), so `.shell-sidebar`
  // — the scroll container — takes its `scrollTop` with it. The position is
  // carried across the unmount instead.
  //
  // The two dispose edges get a test EACH. They converge on `disposeSidebar`
  // today, so one read covers both by construction — but convergence is a fact
  // about today's code, not a guarantee, and a test that exercises one arm
  // cannot tell you the other still works.
  describe("issue 2303 — scroll position survives the drawer's unmount", () => {
    const openDrawer = async (container: HTMLElement): Promise<HTMLElement> => {
      const shell = container.querySelector(".shell-mobile") as HTMLElement;
      swipeHorizontally(shell, 5, 200, 300);
      await waitFor(() => {
        expect(container.querySelector(".shell-sidebar.open")).not.toBeNull();
      });
      return container.querySelector(".shell-sidebar") as HTMLElement;
    };

    it("restores it when the SIDEBAR_EXIT_FLOOR_MS backstop is what disposed the drawer", async () => {
      mobileState.value = true;
      const { container } = render(() => <Shell />);

      const aside = await openDrawer(container);
      aside.scrollTop = 120;

      // Close and let it go the whole way on the timer. jsdom emits no
      // transitionend of its own, so NOT firing one is what isolates this arm:
      // the backstop is the only edge that can dispose here.
      fireEvent.click(container.querySelector(".shell-drawer-backdrop") as HTMLElement);
      await waitFor(() => expect(container.querySelectorAll(".shell-sidebar").length).toBe(0), {
        timeout: 1_000,
      });

      const reopened = await openDrawer(container);
      await waitFor(() => expect(reopened.scrollTop).toBe(120));
    });

    it("restores it when the transform transitionend is what disposed the drawer", async () => {
      mobileState.value = true;
      const { container } = render(() => <Shell />);

      const aside = await openDrawer(container);
      aside.scrollTop = 96;

      fireEvent.click(container.querySelector(".shell-drawer-backdrop") as HTMLElement);
      fireEvent.transitionEnd(aside, { propertyName: "transform" });

      // The 150ms budget is the ORACLE that separates this arm from the one
      // above: SIDEBAR_EXIT_FLOOR_MS is 400, so a disposal inside 150ms cannot
      // be the backstop's doing. Without the budget both tests would pass on
      // the timer alone and the transitionend read would be untested.
      await waitFor(() => expect(container.querySelectorAll(".shell-sidebar").length).toBe(0), {
        timeout: 150,
      });

      const reopened = await openDrawer(container);
      await waitFor(() => expect(reopened.scrollTop).toBe(96));
    });

    it("clamps to the REOPENED list's height when channels were parted while it was closed", async () => {
      mobileState.value = true;
      const { container } = render(() => <Shell />);

      const aside = await openDrawer(container);
      aside.scrollTop = 500;

      fireEvent.click(container.querySelector(".shell-drawer-backdrop") as HTMLElement);
      fireEvent.transitionEnd(aside, { propertyName: "transform" });
      await waitFor(() => expect(container.querySelectorAll(".shell-sidebar").length).toBe(0), {
        timeout: 150,
      });

      // jsdom runs no layout: `scrollHeight` and `clientHeight` are 0 for every
      // element and an over-large `scrollTop` is stored verbatim rather than
      // clamped. Both were measured before this test was written. So the
      // shorter list is STAGED on the prototype — measured as configurable —
      // and what is under test is this component's arithmetic, not a browser's.
      const proto = HTMLElement.prototype;
      const realScrollHeight = Object.getOwnPropertyDescriptor(proto, "scrollHeight");
      const realClientHeight = Object.getOwnPropertyDescriptor(proto, "clientHeight");
      Object.defineProperty(proto, "scrollHeight", { value: 300, configurable: true });
      Object.defineProperty(proto, "clientHeight", { value: 100, configurable: true });

      try {
        const reopened = await openDrawer(container);
        // 500 asked for, 300 - 100 = 200 available.
        await waitFor(() => expect(reopened.scrollTop).toBe(200));
      } finally {
        if (realScrollHeight) Object.defineProperty(proto, "scrollHeight", realScrollHeight);
        if (realClientHeight) Object.defineProperty(proto, "clientHeight", realClientHeight);
      }
    });
  });

  // C6.1: on mobile, a .bottom-bar element IS rendered (BottomBar).
  it("bottom-bar IS rendered on mobile", () => {
    mobileState.value = true;
    const { container } = render(() => <Shell />);
    expect(container.querySelector(".bottom-bar")).toBeTruthy();
  });

  // C6.3: on mobile, there is exactly ONE .topic-bar-hamburger (the members one).
  // The channel-sidebar hamburger is removed on mobile.
  it("exactly one .topic-bar-hamburger rendered on mobile (members only)", async () => {
    mobileState.value = true;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelectorAll(".topic-bar-hamburger").length).toBe(1);
    });
  });

  // C6.3: on mobile, the single hamburger opens the members drawer.
  it("single hamburger on mobile opens members drawer", async () => {
    mobileState.value = true;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".topic-bar-hamburger")).toBeTruthy();
    });
    fireEvent.click(container.querySelector(".topic-bar-hamburger") as HTMLElement);
    expect(container.querySelector(".shell-members")?.classList.contains("open")).toBe(true);
  });

  // CP13 S9: server window now renders compose-box on mobile too — slash-only
  // gate is in compose.ts.
  it("CP13: compose-box IS rendered on mobile when server window is selected", async () => {
    mobileState.value = true;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "$server", kind: "server" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".scrollback-pane")).toBeInTheDocument();
    });
    expect(container.querySelector(".compose-box")).toBeInTheDocument();
  });

  // UX-5 bucket BT (2026-05-19) — narrow-mode chrome+topic compression.
  // BT inlined archive + cog into the TopicBar via `inlineChromeSlot`,
  // dropping the standalone `.shell-chrome` row on mobile-channel.
  //
  // UX-5 bucket BM (2026-05-20) — three buttons on a narrow row was
  // still crowded (vjt 2026-05-19 dogfood). BM compresses again:
  // archive + cog move OUT of the topic-bar and into a bottom-fixed
  // launcher footer inside the mobile members drawer. The topic-bar's
  // right edge now hosts ONLY the hamburger. Mutex `members | settings
  // | archive | none` enforced via lib/mobilePanel.ts. Non-channel
  // mobile windows (home / mentions / admin / server) STILL keep the
  // standalone `.shell-chrome` row — but on those it's now the ☰ RAIL
  // OPENER (#71 INC-2), not a cog, and it opens the same members drawer.
  //
  // #71 INC-2 (R1) — DESKTOP changed: the standalone `.shell-chrome` row was
  // REMOVED (the cog moved to the permanent right rail's ActionCluster,
  // freeing the top for the topic). The desktop cases below assert the new
  // shape (no chrome row; cog in `.shell-members`). The mobile footer's
  // settings cog was DEDUPED into the drawer-top ActionCluster too.
  describe("UX-5 buckets BT + BM — narrow-mode chrome+topic compression", () => {
    it("mobile channel window: NO standalone .shell-chrome row; topic-bar hosts ONLY hamburger (no cog inline)", async () => {
      mobileState.value = true;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".topic-bar")).toBeInTheDocument();
      });
      // Standalone chrome row is NOT mounted in the channel-window branch.
      expect(container.querySelector(".shell-chrome")).toBeNull();
      // BM: the cog is NO LONGER inline in the topic-bar.
      expect(container.querySelector(".topic-bar [data-testid='shell-chrome-cog']")).toBeNull();
      // Only the hamburger survives on the topic-bar's right edge.
      expect(container.querySelector(".topic-bar .topic-bar-hamburger")).not.toBeNull();
    });

    it("#473 mobile channel window: cog + themes + archive all live in the RailActions drawer; no footer", async () => {
      mobileState.value = true;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-members .rail-actions")).toBeInTheDocument();
      });
      // #473 — the cog + themes + archive launchers all fold into the ONE rail
      // surface (no more top ActionCluster, no more nav-launcher footer). #500 —
      // they collapsed behind the launcher, so open it, then assert they are
      // reachable inside the expanded menu. testids kept where the button
      // survives.
      openRailMenu();
      const menu = container.querySelector(".shell-members .rail-actions-menu");
      expect(menu?.querySelector("[data-testid='action-cluster-cog']")).not.toBeNull();
      expect(menu?.querySelector("[data-testid='mobile-panel-themes']")).not.toBeNull();
      // archive folds INTO the menu (was the held mobile-only footer, now
      // deleted). The single grouped ArchiveModal is opened from here.
      expect(menu?.querySelector("[data-testid='mobile-panel-archive']")).not.toBeNull();
      expect(container.querySelector(".shell-members .mobile-panel-actions")).toBeNull();
    });

    // #881 — the composition, both halves of vjt's ruling in one test. A
    // NON-joined channel window is the case with no second door: `.shell-chrome`
    // is suppressed for `kind === "channel"`, so the TopicBar ☰ is the only way
    // into the rail, and the rail is where Archive / Settings / Rooms / Admin
    // live. Gating that ☰ on joinedness therefore deleted the navigation, not a
    // members toggle. Asserted here as the OUTCOME (the doors are reachable),
    // together with the half that must NOT change: no members list.
    it("#881 mobile NON-joined channel: the rail doors are reachable and the members list stays absent", async () => {
      mobileState.value = true;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      mockWindowIsJoined.mockReturnValue(false);
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".topic-bar")).toBeInTheDocument();
      });
      // The channel branch mounts no `.shell-chrome`, so there is no fallback
      // opener — if the hamburger is gone, the rail is unreachable, full stop.
      expect(container.querySelector(".shell-chrome")).toBeNull();
      const hamburger = container.querySelector(".topic-bar .topic-bar-hamburger");
      expect(hamburger).not.toBeNull();

      fireEvent.click(hamburger as HTMLElement);
      expect(container.querySelector(".shell-members")?.classList.contains("open")).toBe(true);

      openRailMenu();
      const menu = container.querySelector(".shell-members .rail-actions-menu");
      expect(menu?.querySelector("[data-testid='mobile-panel-archive']")).not.toBeNull();
      expect(menu?.querySelector("[data-testid='action-cluster-cog']")).not.toBeNull();
      expect(menu?.querySelector("[data-testid='mobile-panel-list']")).not.toBeNull();

      // The other half of the ruling: only the members list is genuinely
      // absent. This is what the joinedness predicate is FOR.
      expect(container.querySelector(".shell-members .members-pane")).toBeNull();
    });

    it("mobile home window: standalone .shell-chrome row STAYS (no TopicBar / drawer to absorb buttons)", async () => {
      mobileState.value = true;
      selectionState.setSelSig({ networkSlug: "$home", channelName: "$home", kind: "home" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector("[data-testid='shell-chrome']")).toBeInTheDocument();
      });
      expect(container.querySelector(".shell-chrome")).not.toBeNull();
      expect(container.querySelector(".topic-bar")).toBeNull();
    });

    // #1050 — the /list window is the third exclusion, joining channel (the
    // TopicBar hosts the ☰ in flow) and admin (AdminPane mounts the same
    // opener inline in its own header). The directory pane already puts its
    // close ✕ in the top-right corner, and since #985 the floated ☰ lands
    // there too at z-index 41 — so the tap that should leave the directory
    // opened the rail instead. Owner's call: this window does not want the
    // rail at all, so the ROW goes. Whole-row, not `display: none` on the
    // glyph: hiding the button would leave `.shell-chrome` in the tree with
    // its z-index and its zero-height box still over the pane header.
    it("mobile /list window: the standalone .shell-chrome row is SUPPRESSED (#1050)", async () => {
      mobileState.value = true;
      selectionState.setSelSig({
        networkSlug: "freenode",
        channelName: LIST_WINDOW_NAME,
        kind: "list",
      });
      const { container } = render(() => <Shell />);
      // Barrier on the branch actually mounting, so an empty render cannot
      // pass this by rendering nothing at all.
      await waitFor(() => {
        expect(container.querySelector(".directory-pane")).not.toBeNull();
      });
      expect(container.querySelector(".shell-chrome")).toBeNull();
      expect(container.querySelector("[data-testid='shell-chrome-rail-opener']")).toBeNull();
    });

    // issue 2333 — mentions is the fourth exclusion, with admin's remedy and
    // not #1050's: the floated ☰ landed on the header's ✕ exactly as on /list,
    // but this window keeps its rail door, re-homed INTO its header before the
    // ✕. The door must still OPEN the rail, or the exclusion traded an overlap
    // for a stranded window.
    it("mobile mentions window: the .shell-chrome row is SUPPRESSED and the header hosts the rail door (issue 2333)", async () => {
      mobileState.value = true;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "", kind: "mentions" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".mentions-window")).not.toBeNull();
      });
      expect(container.querySelector(".shell-chrome")).toBeNull();
      const door = container.querySelector<HTMLButtonElement>(
        ".mentions-header-main .topic-bar-hamburger",
      );
      expect(door).not.toBeNull();
      // Before the ✕, so the ✕ keeps the corner the float used to cover.
      expect(door?.nextElementSibling?.getAttribute("data-testid")).toBe("mentions-close");
      expect(container.querySelector(".shell-members.open")).toBeNull();
      door?.click();
      await waitFor(() => {
        expect(container.querySelector(".shell-members.open")).not.toBeNull();
      });
    });

    it("desktop mentions window: no rail door in the header — the rail is permanent (issue 2333)", async () => {
      mobileState.value = false;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "", kind: "mentions" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".mentions-window")).not.toBeNull();
      });
      expect(container.querySelector(".mentions-header .topic-bar-hamburger")).toBeNull();
      expect(container.querySelector("[data-testid='mentions-close']")).not.toBeNull();
    });

    it("#71 INC-2 — desktop channel window: NO .shell-chrome row (removed); cog lives in the permanent rail; NO launcher footer", async () => {
      mobileState.value = false;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".topic-bar")).toBeInTheDocument();
      });
      // INC-2 (R1) removed the desktop ShellChrome row — its cog moved to the
      // permanent right rail, freeing the top for the topic.
      expect(container.querySelector(".shell-chrome")).toBeNull();
      // #500 — the cog + archive collapsed behind the launcher; open it, then
      // assert they are reachable inside the rail.
      openRailMenu();
      expect(
        container.querySelector(".shell-members [data-testid='action-cluster-cog']"),
      ).not.toBeNull();
      // #473 — archive folds into the desktop rail too (single archive
      // surface on both form factors).
      expect(
        container.querySelector(".shell-members [data-testid='mobile-panel-archive']"),
      ).not.toBeNull();
      // Desktop topic-bar must NOT inline the chrome buttons.
      expect(container.querySelector(".topic-bar [data-testid='shell-chrome-cog']")).toBeNull();
      // #473 — the launcher footer is gone entirely (never mobile- nor
      // desktop-mounted); archive is a first-class RailActions button now.
      expect(container.querySelector(".shell-members .mobile-panel-actions")).toBeNull();
    });
  });

  // UX-6 bucket C (2026-05-21) — admin button in mobile drawer footer
  // (vjt iPhone-dogfood Bug 3). Pre-bucket the mobile launcher footer
  // hosted only settings + archive; admins had to open the LEFT
  // sidebar drawer and scroll to the 🔧 row to reach AdminPane on
  // mobile. Bucket adds a 4th launcher button gated on `isAdmin()`
  // mirroring the Sidebar admin row gate (single source of truth).
  // Tap dispatches the same selection-driven admin window navigation
  // that Sidebar + SettingsDrawer entries use ($admin/$admin/admin).
  describe("UX-6 bucket C / #473 — admin launcher button in the RailActions drawer", () => {
    it("admin user: the RailActions drawer hosts the admin button", async () => {
      mobileState.value = true;
      userHolder.current = {
        kind: "user",
        id: "u1",
        name: "vjt",
        is_admin: true,
        inserted_at: "x",
      };
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-members .rail-actions")).toBeInTheDocument();
      });
      // #500 — admin collapsed behind the launcher; open it, then assert the
      // capability-gated button is reachable in the menu.
      openRailMenu();
      const menu = container.querySelector(".shell-members .rail-actions-menu");
      expect(menu?.querySelector("[data-testid='mobile-panel-admin']")).not.toBeNull();
    });

    it("non-admin user: the RailActions drawer does NOT render the admin button", async () => {
      mobileState.value = true;
      userHolder.current = {
        kind: "user",
        id: "u1",
        name: "vjt",
        is_admin: false,
        inserted_at: "x",
      };
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-members .rail-actions")).toBeInTheDocument();
      });
      // #500 — open the launcher FIRST: with the menu collapsed every button is
      // absent, so the gate must be asserted with the menu OPEN (the other
      // buttons present, admin absent) — else it would pass trivially.
      openRailMenu();
      const menu = container.querySelector(".shell-members .rail-actions-menu");
      expect(menu?.querySelector("[data-testid='action-cluster-cog']")).not.toBeNull();
      expect(menu?.querySelector("[data-testid='mobile-panel-admin']")).toBeNull();
    });

    it("admin tap: dispatches selection to $admin window (same handler as Sidebar admin row)", async () => {
      mobileState.value = true;
      userHolder.current = {
        kind: "user",
        id: "u1",
        name: "vjt",
        is_admin: true,
        inserted_at: "x",
      };
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      // #500 — open the launcher, then reach + tap the admin button in the menu.
      await waitFor(() => {
        expect(container.querySelector(".shell-members .rail-actions-launcher")).not.toBeNull();
      });
      openRailMenu();
      const btn = container.querySelector<HTMLButtonElement>(
        ".shell-members .rail-actions-menu [data-testid='mobile-panel-admin']",
      );
      expect(btn).not.toBeNull();
      fireEvent.click(btn as HTMLButtonElement);
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$admin",
        channelName: "$admin",
        kind: "admin",
      });
    });

    it("admin tap: closes the members drawer (mutex with settings/archive)", async () => {
      mobileState.value = true;
      userHolder.current = {
        kind: "user",
        id: "u1",
        name: "vjt",
        is_admin: true,
        inserted_at: "x",
      };
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      // Open the drawer first via TopicBar hamburger (BM mutex).
      const hamburger = await waitFor(() => {
        const h = container.querySelector<HTMLButtonElement>(".topic-bar .topic-bar-hamburger");
        expect(h).not.toBeNull();
        return h as HTMLButtonElement;
      });
      fireEvent.click(hamburger);
      await waitFor(() => {
        expect(container.querySelector(".shell-members.open")).not.toBeNull();
      });
      // #500 — inside the open drawer, open the launcher, then tap admin.
      openRailMenu();
      const btn = container.querySelector<HTMLButtonElement>(
        ".shell-members .rail-actions-menu [data-testid='mobile-panel-admin']",
      );
      expect(btn).not.toBeNull();
      fireEvent.click(btn as HTMLButtonElement);
      // Same mutex shape as openSettingsPanel — drawer closes before
      // navigating to the launched surface.
      await waitFor(() => {
        expect(container.querySelector(".shell-members.open")).toBeNull();
      });
    });
  });
});

// #361 — mobile list launcher (channel directory / $list). Pre-bucket
// the ONLY way to open the $list window on the mobile narrow layout was
// to TYPE `/list` — the desktop sidebar $list row has no mobile
// equivalent. This bucket adds a 📇 launcher to the drawer-footer
// `.mobile-panel-actions` (the #291 right-bar hub) that dispatches the
// same selection-driven navigation the desktop sidebar $list row uses,
// and MOVES the archive launcher to the END of the row (archive is the
// de-emphasised trailing affordance; list joins home as a primary
// window-nav launcher near the left). Selection-driven + mutex shape
// mirror the home/admin launchers.
describe("#361 / #473 — rooms (list) launcher in the RailActions drawer", () => {
  it("mobile channel: the drawer hosts the 📇 rooms launcher (network context present)", async () => {
    mobileState.value = true;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".shell-members .rail-actions")).toBeInTheDocument();
    });
    // #500 — open the launcher, then assert rooms is reachable in the menu.
    openRailMenu();
    const menu = container.querySelector(".shell-members .rail-actions-menu");
    // #473 — relabelled "rooms" but testid stays mobile-panel-list.
    expect(menu?.querySelector("[data-testid='mobile-panel-list']")).not.toBeNull();
  });

  it("rooms tap: dispatches selection to the $list window for the active network", async () => {
    mobileState.value = true;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    // #500 — open the launcher, then reach + tap rooms in the menu.
    await waitFor(() => {
      expect(container.querySelector(".shell-members .rail-actions-launcher")).not.toBeNull();
    });
    openRailMenu();
    const btn = container.querySelector<HTMLButtonElement>(
      ".shell-members .rail-actions-menu [data-testid='mobile-panel-list']",
    );
    expect(btn).not.toBeNull();
    fireEvent.click(btn as HTMLButtonElement);
    expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
      networkSlug: "freenode",
      channelName: LIST_WINDOW_NAME,
      kind: "list",
    });
  });

  it("rooms tap: closes the members drawer (mutex with settings/archive)", async () => {
    mobileState.value = true;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    // Open the drawer first via the TopicBar hamburger (BM mutex).
    const hamburger = await waitFor(() => {
      const h = container.querySelector<HTMLButtonElement>(".topic-bar .topic-bar-hamburger");
      expect(h).not.toBeNull();
      return h as HTMLButtonElement;
    });
    fireEvent.click(hamburger);
    await waitFor(() => {
      expect(container.querySelector(".shell-members.open")).not.toBeNull();
    });
    // #500 — inside the open drawer, open the launcher, then tap rooms.
    openRailMenu();
    const btn = container.querySelector<HTMLButtonElement>(
      ".shell-members .rail-actions-menu [data-testid='mobile-panel-list']",
    );
    expect(btn).not.toBeNull();
    fireEvent.click(btn as HTMLButtonElement);
    // Same mutex shape as openSettingsPanel/openAdminPanel — the drawer
    // closes before navigating to the launched surface.
    await waitFor(() => {
      expect(container.querySelector(".shell-members.open")).toBeNull();
    });
  });

  it("#473/#986/#950/#682 drawer order: home · rooms · mentions · radio · themes · archive · settings · admin · denoise · mute · quit", async () => {
    mobileState.value = true;
    userHolder.current = {
      kind: "user",
      id: "u1",
      name: "vjt",
      is_admin: true,
      inserted_at: "x",
    };
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".shell-members .rail-actions")).toBeInTheDocument();
    });
    // #500 — open the launcher; the actions live in the expanded menu now. The
    // launcher itself also carries `.rail-action`, so scope the order query to
    // the MENU to assert only the action buttons.
    openRailMenu();
    const menu = container.querySelector(".shell-members .rail-actions-menu");
    const order = Array.from(menu?.querySelectorAll<HTMLElement>(".rail-action") ?? []).map((b) =>
      b.getAttribute("data-testid"),
    );
    // #473 — the drawer carries the launchers in the issue's order. Archive is
    // now a first-class button (always-on, between themes and the cog); denoise
    // is the channel-gated trailer, present on this channel window. testids kept
    // where the button survives.
    // #986 — mentions joins the navigation set (this fixture seeds a freenode
    // bundle) and the lifecycle pair closes the list, AFTER it: the
    // conventional slot for a destructive verb. `detach-btn` is absent here
    // and that is CORRECT — the auth mock above returns `getSubject() => null`,
    // and a null subject is not a persistent identity, so `canDetach()` is
    // false. The full ten-row order with a real subject is asserted in
    // RailActions.test.tsx, which owns that gate.
    expect(order).toEqual([
      "mobile-panel-home",
      "mobile-panel-list",
      "rail-action-mentions",
      "rail-action-radio",
      "mobile-panel-themes",
      "mobile-panel-archive",
      "action-cluster-cog",
      "mobile-panel-admin",
      "presence-toggle",
      // #950 — the mute/snooze picker joins the per-conversation pair, right
      // after denoise: both are gated on the selected window, and this fixture
      // has a channel selected.
      "rail-action-mute",
      "quit-irc-btn",
    ]);
    // The mobile-only launcher footer is gone entirely.
    expect(container.querySelector(".shell-members .mobile-panel-actions")).toBeNull();
  });
});

// M-cluster M-7 — admin pane lifecycle on Shell. The drawer entry +
// pane content live in SettingsDrawer.test.tsx + AdminPane.test.tsx
// respectively; these tests pin the Shell-level wiring: pane mounts
// when admin clicks the drawer entry, replaces channel content,
// auto-redirects to home on demote.
//
// UX-4 bucket N (2026-05-19) — pane mount is now selection-driven:
// `<Show when={sel.kind === "admin" && isAdmin()}>`. The rail's 🔧 admin
// launcher sets selection to the admin window; the dedicated sidebar admin
// row does the same. (#986 removed a third, duplicate door — the settings
// drawer's "admin console" entry — and its `onOpenAdmin` prop with it, so
// the tests below drive the rail.) Demote-mid-session
// redirects selection back to home (was: flip adminOpen=false; now:
// setSelectedChannel(home), which collapses the admin Show AND lands
// the operator on a deterministic window). Tests below pin both paths.
describe("Shell — M-7/N admin pane lifecycle", () => {
  it("does NOT render the admin pane for a non-admin user even after settings open", () => {
    userHolder.current = { kind: "user", id: "u1", name: "vjt", is_admin: false, inserted_at: "x" };
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    expect(container.querySelector(".admin-pane")).toBeNull();
    // #986 — the drawer entry is gone outright; the rail launcher is the one
    // door and stays isAdmin()-gated.
    expect(container.querySelector(".admin-console-entry")).toBeNull();
    openRailMenu();
    expect(screen.queryByTestId("mobile-panel-admin")).toBeNull();
  });

  it("admin user can open the admin pane via the rail launcher; channel pane unmounts", async () => {
    userHolder.current = { kind: "user", id: "u1", name: "vjt", is_admin: true, inserted_at: "x" };
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    // Pre-click — channel content visible, no admin pane.
    expect(container.querySelector(".admin-pane")).toBeNull();
    expect(container.querySelector(".scrollback-pane")).toBeInTheDocument();
    // #500/#986 — the actions are behind the rail launcher; the 🔧 admin
    // entry is the ONE door to the pane now.
    openRailMenu();
    fireEvent.click(await screen.findByTestId("mobile-panel-admin"));
    // UX-4 bucket N — selection-driven: the launcher sets selection to the
    // admin window. Shell's `<Show when={sel.kind === "admin" && isAdmin()}>`
    // flips true on the next reactive cycle.
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$admin",
        channelName: "$admin",
        kind: "admin",
      });
    });
    await waitFor(() => {
      expect(container.querySelector(".admin-pane")).toBeInTheDocument();
    });
    // Channel content must yield — admin pane replaces the main pane.
    expect(container.querySelector(".scrollback-pane")).toBeNull();
  });

  // #1073 — this used to click the pane's × and assert selection landed on
  // home. The × was deleted (vjt: *"la x sparisce"*) and `onClose` with it, so
  // there is no Shell-owned close wiring left to pin. What replaces it is the
  // assertion that Shell hands the pane no such door of its own: the way out is
  // the rail's `home` row acting on selection, driven end to end by
  // `m7-admin-gate-settings-drawer`. The OTHER path to the same landing window
  // — the demote-mid-session redirect — keeps its own test, immediately below.
  it("mounts the admin pane with no close affordance of its own (#1073)", async () => {
    userHolder.current = { kind: "user", id: "u1", name: "vjt", is_admin: true, inserted_at: "x" };
    // Start on admin window directly — equivalent to the post-launcher
    // state. Avoids re-asserting the rail wiring here (covered by the
    // prior test).
    selectionState.setSelSig({ networkSlug: "$admin", channelName: "$admin", kind: "admin" });
    const { container } = render(() => <Shell />);
    await waitFor(() => expect(container.querySelector(".admin-pane")).toBeInTheDocument());
    expect(screen.queryByTestId("admin-pane-close")).toBeNull();
  });

  it("UX-4 N — demote-mid-session redirects selection to home when on admin window", async () => {
    // Admin operator currently sitting on the admin window.
    userHolder.current = { kind: "user", id: "u1", name: "vjt", is_admin: true, inserted_at: "x" };
    selectionState.setSelSig({ networkSlug: "$admin", channelName: "$admin", kind: "admin" });
    render(() => <Shell />);
    // Demote: flip is_admin to false on the same holder. userHolder is
    // backed by a real Solid signal, so Shell's demote effect (which
    // reads isAdmin → user()) observes the flip and redirects to home.
    userHolder.current = {
      kind: "user",
      id: "u1",
      name: "vjt",
      is_admin: false,
      inserted_at: "x",
    };
    await waitFor(() => {
      expect(selectionState.setSelectedChannelMock).toHaveBeenCalledWith({
        networkSlug: "$home",
        channelName: "$home",
        kind: "home",
      });
    });
  });
});

// UX-4 bucket M (2026-05-19) — Shell.tsx's post-login bootstrap effect
// calls loadUploadTtlSeconds once when BOTH token + /me have resolved.
// Without this, the operator's saved upload-TTL preference would
// silently default to host.defaultTtl on the first upload after every
// page reload (until the SettingsDrawer was opened at least once).
// NOTE: SettingsDrawer also calls loadUploadTtlSeconds in onMount
// (drawer is mounted inside Shell even when closed, so its onMount
// fires regardless). These tests assert the SHELL bootstrap fires
// independently — the assertion is "at least one call when conditions
// met" + "exact call shape" rather than count-strict.
describe("Shell — upload-TTL bootstrap (UX-4 bucket M)", () => {
  it("loads the server preference when token + user are both present", async () => {
    const orch = await import("../lib/uploadOrchestrator");
    tokenHolder.value = "test-bearer";
    userHolder.current = { kind: "user", id: "u1", name: "vjt", is_admin: false, inserted_at: "x" };

    render(() => <Shell />);

    await waitFor(() => {
      expect(orch.loadUploadTtlSeconds).toHaveBeenCalledWith("test-bearer");
    });
  });

  it("does NOT load via the Shell-level bootstrap when token is absent", async () => {
    const orch = await import("../lib/uploadOrchestrator");
    tokenHolder.value = null;
    userHolder.current = { kind: "user", id: "u1", name: "vjt", is_admin: false, inserted_at: "x" };

    render(() => <Shell />);

    // SettingsDrawer's onMount ALSO gates on token() !== null, so with
    // no token there's no call from either source.
    await Promise.resolve();
    expect(orch.loadUploadTtlSeconds).not.toHaveBeenCalled();
  });
});

// #608 — overlay-refcount leak on same-tick open→close (the stuck-scroll
// root cause). Shell's members-drawer + admin-pane locks DEFERRED their
// pushOverlay a microtask while popping synchronously on close. A same-tick
// open→close therefore ran pop (clamped at 0) BEFORE the deferred push, which
// then stranded overlayCount() at 1 forever — freezing ScrollbackPane's
// snapshot for the session (button hidden, no tail-follow, sends overwritten;
// cured only by force-close). The fix routes both locks through
// createOverlayLock, whose deferred push RE-CHECKS the open edge and skips a
// push whose overlay already closed. These pin the observable contract: the
// refcount always returns to 0 across a rapid open→close cycle.
//
// The same-tick sequence (open, then close BEFORE flushing the deferred push,
// then flush a macrotask) is the deterministic reproduction — measured against
// the pre-fix code, which stranded the count at 1 here.
const flushMacrotask = (): Promise<void> => new Promise((r) => setTimeout(r, 0));

describe("Shell — #608 overlay-refcount leak on same-tick open→close", () => {
  it("members drawer does NOT strand the overlay refcount", async () => {
    resetOverlay();
    mobileState.value = true;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    const hamburger = await waitFor(() => {
      const h = container.querySelector<HTMLButtonElement>(".topic-bar .topic-bar-hamburger");
      expect(h).not.toBeNull();
      return h as HTMLButtonElement;
    });
    // Same-tick open→close: the toggle opens (schedules the deferred push)
    // then closes (synchronous pop) before the push microtask flushes.
    fireEvent.click(hamburger);
    fireEvent.click(hamburger);
    await flushMacrotask();
    expect(overlayCount()).toBe(0);
  });

  it("admin pane does NOT strand the overlay refcount", async () => {
    resetOverlay();
    mobileState.value = true;
    userHolder.current = { kind: "user", id: "u1", name: "vjt", is_admin: true, inserted_at: "x" };
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    render(() => <Shell />);
    await flushMacrotask();
    // Same-tick open→close of the admin window: select admin (schedules the
    // deferred push) then return to the channel (synchronous pop) before the
    // push microtask flushes.
    selectionState.setSelSig({ networkSlug: "$admin", channelName: "$admin", kind: "admin" });
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    await flushMacrotask();
    expect(overlayCount()).toBe(0);
  });
});

// #1701 — vjt's ruling (relayed from IRC, 2026-08-24): the docked player stays
// at the bottom of the main view but moves BELOW the compose box, between it
// and the bottom bar. It is none of the three options that were on the table,
// and taking the player out of the contested corner is the whole point: nothing
// is hidden and nothing is gated by window kind, so #1051's ☰ ruling and the
// four e2e specs that pin it are untouched.
//
// TWO assertions, and the pair is what carries the meaning. Document order
// alone says only "later in the tree" — satisfied equally by a player hoisted
// out to a sibling of `.shell-main`, which renders BELOW the bottom bar and not
// between the two. Shared parent alone says only "same column" — satisfied
// equally by today's above-compose mount. Together they say "inside the compose
// box's own flex column, after it", which is the ruling verbatim.
//
// jsdom applies no stylesheet and computes no layout, so the fact that turns
// document order into VISUAL order is read off the CSS text instead — the same
// reason `audioMiniPlayerLayout` guards this bar's flex contract that way.
describe("#1701 — the docked player sits below the compose box", () => {
  beforeEach(() => {
    // jsdom implements no HTMLMediaElement playback, and mounting the bar drives
    // `play()` through the open effect. Same stubs `AudioMiniPlayer.test` installs.
    vi.spyOn(HTMLMediaElement.prototype, "play").mockImplementation(() => Promise.resolve());
    vi.spyOn(HTMLMediaElement.prototype, "pause").mockImplementation(() => {});
    vi.spyOn(HTMLMediaElement.prototype, "load").mockImplementation(() => {});
  });

  afterEach(() => {
    // The audio store is a module singleton: a bar left mounted here leaks into
    // every sibling suite that counts elements in the shell.
    closeAudio();
    vi.restoreAllMocks();
  });

  it.each([
    ["mobile", true],
    ["desktop", false],
  ])("on %s it renders in the compose box's column, after it", async (_form, mobile) => {
    mobileState.value = mobile;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    // An UPLOAD href on purpose. `radio.ts` derives the tuned station by matching
    // this against the curated table's exact `streamUrl`, and a station tunes
    // `nowPlaying`'s poll at `api.somafm.com` — a live third-party request from a
    // unit test. An `/uploads/` URL cannot match, so nothing reaches the network.
    playAudio("https://grappa.example/uploads/abc", null);
    const { container } = render(() => <Shell />);

    // Anti-false-green: assert the bar is actually mounted before measuring
    // where it is. An unmounted player trivially satisfies "not above compose".
    const player = await waitFor(() => {
      const el = container.querySelector(".audio-mini-player");
      expect(el, "the docked bar must be mounted for this to measure anything").not.toBeNull();
      return el as HTMLElement;
    });
    const compose = container.querySelector(".compose-box") as HTMLElement | null;
    expect(compose, "the compose box must be mounted").not.toBeNull();
    if (compose === null) return;

    // #1896 — `closest`, not `parentElement`, and the change is forced rather
    // than chosen: the bar is portalled into `<AudioDock />` now, so between it
    // and the column sit the dock and the container Solid's <Portal> builds.
    // The RULING is unchanged and so is what this rejects — a player hoisted
    // out to a sibling of `.shell-main` has no `.drop-upload-zone` ancestor at
    // all, which is the shape the original assertion was written against. What
    // it can no longer see on its own is the two wrappers turning "flex item of
    // the column" into "grandchild of it", so the sibling assertion below reads
    // that off the stylesheet: `display: contents` is what keeps document
    // ancestry and LAYOUT saying the same thing here.
    expect(
      player.closest(".drop-upload-zone"),
      "the bar sits in the compose box's column — hoisting it out puts it under the bottom bar",
    ).toBe(compose.parentElement);
    expect(
      compose.compareDocumentPosition(player) & Node.DOCUMENT_POSITION_FOLLOWING,
      "the bar must come AFTER the compose box, not before it",
    ).toBeTruthy();
  });

  it("the boxes the dock adds are out of layout, so the bar is still a flex item of that column", () => {
    // #1896 — the other half of the assertion above. Two wrappers now stand
    // between `.drop-upload-zone` and `.audio-mini-player`; `display: contents`
    // removes them from layout so the column lays the bar out directly. Read
    // off the CSS text for the reason `audioMiniPlayerLayout` gives: jsdom
    // applies no stylesheet, so a DOM assertion cannot see this at all.
    //
    // Asserted through the GROUP, spelled verbatim, the way that file reads its
    // unshrinkable-controls rule: `nestedRuleBodies` matches the selector list
    // exactly, so dropping either member throws `CSS rule not found` instead of
    // quietly measuring a rule that no longer covers both wrappers. One wrapper
    // left in layout is enough to make the bar a grandchild of the column.
    const bodies = nestedRuleBodies(".audio-dock,\n.audio-dock-portal");
    expect(bodies.length, "the dock pair must be declared in exactly one block").toBe(1);
    expect(bodies[0]).toMatch(/display:\s*contents/);
  });

  it("that column is a plain top-to-bottom flex, so document order IS visual order", () => {
    // `order` would break the equivalence silently; measured, the property
    // appears nowhere in the sheet, so this one declaration is the whole link.
    const bodies = nestedRuleBodies(".drop-upload-zone");
    expect(bodies.length, ".drop-upload-zone must be declared in exactly one block").toBe(1);
    expect(bodies[0]).toMatch(/flex-direction:\s*column/);
  });
});

// #1896 — ROTATION. The two shells are a JSX branch, not a CSS toggle, and a
// phone whose landscape CSS width clears 768px crosses it every time it is
// turned. Solid then destroys one subtree and builds the other, and the player
// used to be mounted INSIDE both — so the `<audio>` on the far side was a
// different element, its open effect ran as a first tune, and for a STREAM
// `mustRefetch()` is true: a new HTTP connection to the station. That is the
// audible gap the reporter heard, and the autoplay is the "restarts on its own".
//
// WHY THE ELEMENT'S IDENTITY IS THE ASSERTION AND NOT `play()` CALL COUNTS.
// Counting `play()` would pass just as well for a rebuilt element that happened
// not to autoplay — a green that says nothing about the transport surviving.
// The element is what holds the connection, so the element is what must be the
// same object. It is marked before the flip rather than compared by tag: a
// fresh `<audio>` is `toBeInstanceOf`-identical to the old one and `querySelector`
// would happily hand back the replacement.
//
// The three controls around it are load-bearing:
//   * the bar must be MOUNTED before the flip (an absent player trivially
//     survives one);
//   * the branch must actually have SWITCHED (a resize that does not cross the
//     breakpoint is the false green this whole file is about);
//   * the chrome must be present again AFTER the flip — the element surviving
//     is worthless if the transport it drives went with the old subtree.
describe("#1896 — crossing the mobile breakpoint does not rebuild the audio element", () => {
  beforeEach(() => {
    vi.spyOn(HTMLMediaElement.prototype, "play").mockImplementation(() => Promise.resolve());
    vi.spyOn(HTMLMediaElement.prototype, "pause").mockImplementation(() => {});
    vi.spyOn(HTMLMediaElement.prototype, "load").mockImplementation(() => {});
  });

  afterEach(() => {
    closeAudio();
    vi.restoreAllMocks();
  });

  it.each([
    ["portrait → landscape", true],
    ["landscape → portrait", false],
  ])("%s keeps the SAME <audio> element and re-docks the bar", async (_turn, startMobile) => {
    mobileState.value = startMobile;
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    // An UPLOAD href, for the same reason #1701's sibling gives: a station href
    // would tune `nowPlaying`'s poll at a third party from a unit test.
    playAudio("https://grappa.example/uploads/abc", null);
    const { container } = render(() => <Shell />);

    const before = await waitFor(() => {
      const el = container.querySelector("audio");
      expect(el, "the player must be mounted for a rotation to mean anything").not.toBeNull();
      expect(
        container.querySelector(".audio-mini-player"),
        "the transport must be docked before the flip",
      ).not.toBeNull();
      return el as HTMLAudioElement;
    });
    before.dataset.rotationProbe = "survived";

    // THE ROTATION.
    mobileState.value = !startMobile;

    // Control: the branch really did switch. Without this the assertions below
    // would pass on a rotation that never crossed the breakpoint.
    expect(
      container.querySelector(startMobile ? ".shell-mobile" : ".shell:not(.shell-mobile)"),
      "the shell that was live before the flip must be gone",
    ).toBeNull();

    const after = container.querySelector("audio");
    expect(after, "there must still be exactly one player").not.toBeNull();
    expect(container.querySelectorAll("audio").length).toBe(1);
    expect(after, "the element must be the SAME object, not a fresh one").toBe(before);
    expect((after as HTMLAudioElement).dataset.rotationProbe).toBe("survived");
    expect(
      container.querySelector(".audio-mini-player"),
      "the transport must have followed into the other shell's dock",
    ).not.toBeNull();
  });
});

// #1766 — the mobile window bar becomes opt-OUT, and turning it off must not
// leave the phone navigable only by an invisible edge swipe.
//
// Two halves, and the second is the one worth the file. The gate itself is one
// `<Show>`; what needs pinning is that it is a MOUNT gate and not a CSS one
// (BottomBar carries no internal display guard by design, and a hidden bar
// would keep running #327's double-rAF scroll-into-view against a strip nobody
// can see), and that the door which replaces it actually appears — #71's
// second ruling refused drawer-only navigation as a default, and #1041's
// left-edge swipe is gesture-only with zero affordance.
//
// The default-ON case is asserted next to the off case on purpose: a dozen e2e
// specs address `.bottom-bar`, so a gate that got the polarity backwards would
// be caught here rather than in the e2e cascade.
describe("#1766 — the mobile window bar is opt-out, and the ☰ ships with the opt-out", () => {
  afterEach(() => {
    setShowBottomBar(true);
  });

  it("renders the bar by default — the preference ships ON", () => {
    mobileState.value = true;
    const { container } = render(() => <Shell />);
    expect(container.querySelector(".bottom-bar")).not.toBeNull();
  });

  it("drops the bar from the DOM when the preference is off (a MOUNT gate, not display:none)", () => {
    mobileState.value = true;
    setShowBottomBar(false);
    const { container } = render(() => <Shell />);
    expect(container.querySelectorAll(".bottom-bar").length).toBe(0);
  });

  it("re-mounts the bar live when the preference flips back on", async () => {
    mobileState.value = true;
    setShowBottomBar(false);
    const { container } = render(() => <Shell />);
    expect(container.querySelector(".bottom-bar")).toBeNull();

    setShowBottomBar(true);
    await waitFor(() => {
      expect(container.querySelector(".bottom-bar")).not.toBeNull();
    });
  });

  describe("the left ☰ on a CHANNEL window (PaneTopBar's leading slot)", () => {
    it("is absent while the bar is shown — no second door nobody asked for", async () => {
      mobileState.value = true;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".topic-bar")).not.toBeNull();
      });
      // The members ☰ is the only one: same count the C6.3 pin above asserts.
      expect(container.querySelectorAll(".topic-bar .topic-bar-hamburger").length).toBe(1);
    });

    it("appears FIRST in the band when the bar is off, with the members ☰ still LAST", async () => {
      mobileState.value = true;
      setShowBottomBar(false);
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      const bar = await waitFor(() => {
        const b = container.querySelector(".topic-bar");
        expect(b).not.toBeNull();
        return b as HTMLElement;
      });

      // Side is CHILD ORDER, not a CSS override — the same fact #1073's
      // characterization pins for the trailing side.
      expect(bar.firstElementChild).toHaveClass("topic-bar-windows-opener");
      expect(bar.lastElementChild).toHaveClass("topic-bar-hamburger");
      expect(bar.children.length).toBe(3);
      expect(bar.children[1]).toHaveClass("topic-bar-header");
    });

    // 🔴 `.topic-bar-hamburger` is not a style hook, it is the NAME OF ONE
    // DOOR, and #1073 wrote that down where it is consumed: `openMembersDrawer`
    // locates the opener BY CLASS and takes `.first()`, because "the class is
    // what they have in common, and it is the thing this helper actually needs
    // — the in-flow opener, whichever pane is mounted". Singular.
    //
    // The first cut of #1766 reused `PaneTopBarRailOpener` for the left door,
    // so with the bar off two buttons wore that class and `.first()` resolved
    // to this one — which opens the WINDOW sidebar, not the members rail.
    // Measured on the integration run, not reasoned about: the fixture opened
    // the sidebar, `.shell-members.open` never appeared, and the retry was
    // occluded by `aside.shell-sidebar.open` until the click deadline elapsed.
    // Twenty-odd specs reach the rail through that helper, so the left door
    // carries its own class and this pins that it keeps doing so.
    it("does NOT wear the members ☰'s class — that class names ONE door", async () => {
      mobileState.value = true;
      setShowBottomBar(false);
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".topic-bar-windows-opener")).not.toBeNull();
      });
      expect(container.querySelectorAll(".topic-bar-hamburger").length).toBe(1);
      expect(container.querySelector(".topic-bar-hamburger")).toHaveAttribute(
        "aria-label",
        "open members sidebar",
      );
    });

    it("names the two doors apart — left is windows, right is members", async () => {
      mobileState.value = true;
      setShowBottomBar(false);
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      render(() => <Shell />);
      await waitFor(() => {
        expect(screen.getByLabelText(/open windows sidebar/i)).toBeInTheDocument();
      });
      expect(screen.getByLabelText(/open members sidebar/i)).toBeInTheDocument();
    });

    // The slot is a PROP, so it is evaluated once when the band mounts. What
    // keeps it live is the `<Show>` INSIDE it: `Show` reads its `when` in its
    // own memo, so the toggle re-runs that memo and not the whole band. Pinned
    // because the alternative — reading the signal where the slot is built —
    // compiles, renders identically on first paint, and then never updates.
    it("appears live when the preference flips, without a remount", async () => {
      mobileState.value = true;
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".topic-bar")).not.toBeNull();
      });
      expect(screen.queryByLabelText(/open windows sidebar/i)).toBeNull();

      setShowBottomBar(false);
      await waitFor(() => {
        expect(screen.getByLabelText(/open windows sidebar/i)).toBeInTheDocument();
      });

      setShowBottomBar(true);
      await waitFor(() => {
        expect(screen.queryByLabelText(/open windows sidebar/i)).toBeNull();
      });
    });

    it("opens the #1041 channel sidebar — the door the swipe already opens", async () => {
      mobileState.value = true;
      setShowBottomBar(false);
      selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
      const { container } = render(() => <Shell />);
      const opener = await waitFor(() => screen.getByLabelText(/open windows sidebar/i));

      expect(container.querySelector(".shell-sidebar")).toBeNull();
      fireEvent.click(opener);
      await waitFor(() => {
        expect(container.querySelector(".shell-sidebar")).not.toBeNull();
      });
    });
  });

  describe("the left ☰ on a NON-channel window (.shell-chrome)", () => {
    it("is absent while the bar is shown", async () => {
      mobileState.value = true;
      selectionState.setSelSig({
        networkSlug: "freenode",
        channelName: "$server",
        kind: "server",
      });
      const { container } = render(() => <Shell />);
      await waitFor(() => {
        expect(container.querySelector(".shell-chrome")).not.toBeNull();
      });
      const chrome = container.querySelector(".shell-chrome") as HTMLElement;
      expect(chrome.children.length).toBe(1);
      expect(chrome.firstElementChild).toHaveClass("shell-chrome-rail-opener");
    });

    it("appears FIRST when the bar is off, with the rail opener still LAST", async () => {
      mobileState.value = true;
      setShowBottomBar(false);
      selectionState.setSelSig({
        networkSlug: "freenode",
        channelName: "$server",
        kind: "server",
      });
      const { container } = render(() => <Shell />);
      const chrome = await waitFor(() => {
        const c = container.querySelector(".shell-chrome");
        expect(c).not.toBeNull();
        return c as HTMLElement;
      });

      expect(chrome.children.length).toBe(2);
      expect(chrome.firstElementChild).toHaveClass("topic-bar-windows-opener");
      expect(chrome.lastElementChild).toHaveClass("shell-chrome-rail-opener");
    });

    it("opens the channel sidebar from a non-channel window too", async () => {
      mobileState.value = true;
      setShowBottomBar(false);
      selectionState.setSelSig({
        networkSlug: "freenode",
        channelName: "$server",
        kind: "server",
      });
      const { container } = render(() => <Shell />);
      const opener = await waitFor(() => screen.getByLabelText(/open windows sidebar/i));

      fireEvent.click(opener);
      await waitFor(() => {
        expect(container.querySelector(".shell-sidebar")).not.toBeNull();
      });
    });
  });

  // DESKTOP is untouched. The preference is about a bar that only ever renders
  // on mobile, so a desktop shell must gain no ☰ from it — the permanent
  // sidebar is already there, and the topic bar's own ☰ is `display: none`
  // above the breakpoint. This is a JSX assertion and not a CSS one on
  // purpose: the desktop branch must not MOUNT a door it then hides.
  it("desktop mounts no left ☰, whatever the preference says", async () => {
    mobileState.value = false;
    setShowBottomBar(false);
    selectionState.setSelSig({ networkSlug: "freenode", channelName: "#a", kind: "channel" });
    const { container } = render(() => <Shell />);
    await waitFor(() => {
      expect(container.querySelector(".topic-bar")).not.toBeNull();
    });
    expect(screen.queryByLabelText(/open windows sidebar/i)).toBeNull();
    expect(container.querySelector(".topic-bar")?.children.length).toBe(2);
  });
});

// issue 2430 — the encrypted pane keeps per-chat state (a draft, a key being
// pasted, a search): it must never carry it into another chat. Shell gives
// every encrypted window its own pane, so a switch is a fresh mount rather
// than the same pane re-pointed at another peer, which would send Bob's draft
// to Carol, or pin Bob's pasted key to Carol as verified.
// issue 2485 — `encrypted` is the fifth kind kept out of the mobile
// `.shell-chrome` float, with mentions' remedy: its top bar hosts the rail's
// door (the float would land on the shredder). And the emoji comparison's
// dialog opens in the pane, BEHIND the mobile drawer: the drawer goes.
describe("issue 2485 — the encrypted window's chrome", () => {
  const selectBob = () =>
    selectionState.setSelSig({
      networkSlug: "freenode",
      channelName: encryptedWindowName("Bob"),
      kind: "encrypted",
    });

  it("mobile: no .shell-chrome row, the pane hosts the rail door, and its dialog closes the drawer", async () => {
    mobileState.value = true;
    selectBob();
    const { container } = render(() => <Shell />);
    await waitFor(() => expect(screen.getByTestId("e2e-pane-stub")).toBeTruthy());
    expect(container.querySelector(".shell-chrome")).toBeNull();

    const door = screen
      .getByTestId("e2e-pane-stub-bar")
      .querySelector<HTMLButtonElement>(".topic-bar-hamburger");
    expect(door).not.toBeNull();
    expect(container.querySelector(".shell-members.open")).toBeNull();
    door?.click();
    await waitFor(() => expect(container.querySelector(".shell-members.open")).not.toBeNull());

    fireEvent.click(screen.getByTestId("e2e-pane-stub-dialog"));
    await waitFor(() => expect(container.querySelector(".shell-members.open")).toBeNull());
  });

  it("desktop: no door in the pane and nothing to close, the rail is permanent", async () => {
    mobileState.value = false;
    selectBob();
    render(() => <Shell />);
    await waitFor(() => expect(screen.getByTestId("e2e-pane-stub")).toBeTruthy());
    expect(screen.getByTestId("e2e-pane-stub-bar").children).toHaveLength(0);
    expect(screen.queryByTestId("e2e-pane-stub-dialog")).toBeNull();
  });
});

describe("issue 2430 — one encrypted pane per encrypted window", () => {
  it.each([false, true])(
    "another chat, or the same nick on another network, mounts a fresh pane; the same window keeps it (mobile: %s)",
    async (mobile) => {
      mobileState.value = mobile;
      const select = (networkSlug: string, nick: string) =>
        selectionState.setSelSig({
          networkSlug,
          channelName: encryptedWindowName(nick),
          kind: "encrypted",
        });
      select("freenode", "Bob");
      render(() => <Shell />);
      const pane = () => screen.getByTestId("e2e-pane-stub") as HTMLInputElement;
      await waitFor(() => expect(pane().dataset.nick).toBe("Bob"));
      fireEvent.input(pane(), { target: { value: "for Bob only" } });

      // The same window selected again (a second tap on its row) keeps it.
      select("freenode", "Bob");
      await Promise.resolve();
      expect(pane().value).toBe("for Bob only");

      select("freenode", "carol");
      await waitFor(() => expect(pane().dataset.nick).toBe("carol"));
      expect(pane().value).toBe("");
      fireEvent.input(pane(), { target: { value: "for carol on freenode" } });

      select("libera", "carol");
      await waitFor(() => expect(pane().dataset.slug).toBe("libera"));
      expect(pane().value).toBe("");
    },
  );
});

// issue 2465 — iOS, keyboard open: a vertical swipe on a short compose draft
// panned the whole app shell. The non-passive document `touchmove` guard that
// cancels a move nothing can scroll used to attach only while an OVERLAY held
// the lock, so with nothing open it was simply not there. It is the Shell's
// now, for the Shell's whole life — measured here with no overlay open at all.
describe("issue 2465 — the Shell holds the touch guard for its whole life", () => {
  const touchmove = (target: Element): Event => {
    const e = new Event("touchmove", { bubbles: true, cancelable: true });
    target.dispatchEvent(e);
    return e;
  };

  it.each([
    [true, ".shell-mobile"],
    [false, ".shell-main"],
  ])(
    "mobile=%s: a move nothing can scroll is cancelled with NO overlay open",
    (mobile, selector) => {
      resetOverlay();
      mobileState.value = mobile;
      const { container } = render(() => <Shell />);
      const target = container.querySelector(selector);
      expect(target).not.toBeNull();
      // The pre-state the whole case rests on: no surface holds the lock.
      expect(overlayCount()).toBe(0);
      expect(document.documentElement.classList.contains("overlay-open")).toBe(false);
      expect(touchmove(target as Element).defaultPrevented).toBe(true);
    },
  );

  it("unmounting the Shell takes the guard with it", () => {
    resetOverlay();
    const { unmount } = render(() => <Shell />);
    unmount();
    const outside = document.createElement("div");
    document.body.appendChild(outside);
    expect(touchmove(outside).defaultPrevented).toBe(false);
    outside.remove();
  });
});
