import { fireEvent, render, screen, waitFor } from "@solidjs/testing-library";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ActiveWindow } from "../lib/activeWindows";
import { allRules, ruleBody, selectorList } from "./helpers/themeCss";

vi.mock("@solidjs/router", () => ({
  useNavigate: () => vi.fn(),
}));

// issue 2164 — the module stores a NUMBER now, so the two verbs the drawer
// calls are SPIES OVER THE REAL ONES rather than stubs: the clamp is the
// thing under test here (an out-of-range entry must snap the box), and a
// hand-written stub would be a second copy of it that cannot disagree with
// the shipped one. `importOriginal` also keeps the ladder + the bounds real,
// so no preset value is duplicated into this file.
vi.mock("../lib/fontSize", async (importOriginal) => {
  const real = await importOriginal<typeof import("../lib/fontSize")>();
  return {
    ...real,
    getFontSizePx: vi.fn(real.getFontSizePx),
    setFontSizePx: vi.fn(real.setFontSizePx),
  };
});

vi.mock("../lib/timeFormat", () => ({
  getTimeFormat: vi.fn(() => "hms"),
  setTimeFormat: vi.fn(),
}));

// issue 2270 — PARTIAL mock, and the partiality is the test. The key store is
// stubbed so a pick is observable without a real signal, but `renderDate` and
// `resolveLocale` stay REAL: the preview in each option has to be produced by
// the renderer the app actually uses, and a fully-mocked module would let a
// hardcoded label pass.
vi.mock("../lib/dateFormat", async (importOriginal) => {
  const real = await importOriginal<typeof import("../lib/dateFormat")>();
  return { ...real, getDateFormat: vi.fn(() => "auto"), setDateFormat: vi.fn() };
});

// issue 362 — how many languages are complete is the one thing these cases
// change; the texts and the storage are the real ones.
const complete = vi.hoisted(() => ["en"]);
vi.mock("../lib/languages", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/languages")>()),
  COMPLETE: complete,
}));

vi.mock("../lib/colorNicklist", () => ({
  getColoredNicklist: vi.fn(() => false),
  setColoredNicklist: vi.fn(),
}));

vi.mock("../lib/hideNextActive", () => ({
  getHideNextActive: vi.fn(() => false),
  setHideNextActive: vi.fn(),
}));

// #1766 — the third checkbox in the merged fieldset. Mocked like its two
// siblings so a click is observable without a real signal; the SYNCED setter
// it actually calls lives in `displayPrefs.ts` and writes through to this
// module, which is the seam asserted below.
vi.mock("../lib/showBottomBar", () => ({
  getShowBottomBar: vi.fn(() => true),
  setShowBottomBar: vi.fn(),
}));

const subjectHolder = vi.hoisted(() => ({
  current: null as
    | { kind: "user"; id: string; name: string }
    | {
        kind: "visitor";
        id: string;
        nick: string;
        registered?: boolean;
        // #363 — the ephemerality flag the share-session gate reads. #1306
        // made it the ONLY subject-shaped exclusion left, so it finally
        // needs to be expressible here.
        incognito?: boolean;
      }
    | null,
}));
// Spread the REAL auth module so the `isPersistentIdentity` predicate runs
// for real against the stubbed getSubject. #986 moved the drawer's detach
// gate out (lib/lifecycle's `canDetach()` asks the same question for the
// rail), so what this stub still serves here is the visitor / incognito
// share-session gating. Only side-effecting exports stubbed.
vi.mock("../lib/auth", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/auth")>()),
  logout: vi.fn().mockResolvedValue(undefined),
  token: () => "test-bearer",
  getSubject: () => subjectHolder.current,
}));

// #986 — the drawer no longer routes detach/quit at all: those verbs moved
// to the rail actions menu behind the shared confirm modal (RailActions.tsx
// owns their rendering + copy tests; lib/lifecycle.test.ts owns the per-
// subject routing). The drawer still reaches lib/lifecycle for
// `updateIdentity`, so the api verbs stay mocked to keep a click off the
// network. `../lib/quit` stays mocked as a guard: any assertion below that
// the drawer parks something would now be a bug.
vi.mock("../lib/api", async (importOriginal) => ({
  ApiError: (await importOriginal<typeof import("../lib/api")>()).ApiError,
  // #211 phase 7 — the identity editor PATCHes /networks/:slug/identity via
  // lib/lifecycle's updateIdentity, which calls api.updateNetworkIdentity.
  // Stub so the click doesn't hit the network + the call is observable.
  updateNetworkIdentity: vi.fn().mockResolvedValue({
    network: "azzurra",
    nick: "vjt",
    ident: "grp",
    realname: "Real Name",
    auth_method: "none",
  }),
  // issue 1993 — the NickServ password rides the SAME apply button as
  // identity now, so a merged apply reaches `lib/lifecycle`'s
  // `updateNetworkPassword` → `api.putNetworkPassword`. This mock lists its
  // exports explicitly: without the entry the first merged apply dies on
  // "No putNetworkPassword export is defined on the mock".
  putNetworkPassword: vi.fn().mockResolvedValue(undefined),
  // #157 / #478 — the drawer derives the delete-account confirm text from
  // displayNick(me) (user) / visitorNetworkNick(selectedNetwork) (visitor).
  // #478 retired the lowest-id "anchor" pick: the visitor's confirm nick is
  // now the SELECTED network row's nick (kind==="visitor" narrow retained).
  displayNick: (me: { kind: "user"; name: string } | { kind: "visitor" }) =>
    me.kind === "user" ? me.name : "Visitor",
  visitorNetworkNick: (net: { kind: string; nick: string } | null) =>
    net?.kind === "visitor" ? net.nick : null,
}));

// Issue #43 — "quit IRC" composite (park all user-networks + logout)
// already ships in lib/quit.ts; the drawer wires the destructive button
// to it. Mock the composite so the drawer test asserts the wiring, not
// the park/logout fan-out (quit.ts has its own coverage).
vi.mock("../lib/quit", () => ({
  quitAll: vi.fn().mockResolvedValue(undefined),
}));

// M-cluster M-7 — admin gate. SettingsDrawer reads `isAdmin()` from
// `lib/networks` (UX-4 bucket N hoisted the predicate there as the
// single source of truth shared with Shell.tsx pane dispatcher +
// Sidebar.tsx admin row). Mock returns a mutable holder so individual
// tests can flip subject + admin flag; isAdmin computed from the
// hoisted me to keep the existing assertions semantically intact.
const meHolder = vi.hoisted(() => ({
  current: null as
    | { kind: "user"; id: string; name: string; is_admin: boolean; inserted_at: string }
    | {
        kind: "visitor";
        id: string;
        nick: string;
        expires_at: string;
        ident?: string | null;
        realname?: string | null;
        registered?: boolean;
      }
    | null,
}));
// #211 phase 7 — the visitor's network rows (identity editor anchor +
// delete-confirm nick source). Default: one azzurra visitor row.
const networksHolder = vi.hoisted(() => ({
  current: [
    {
      kind: "visitor" as const,
      id: 1,
      slug: "azzurra",
      nick: "vjt",
      ident: null as string | null,
      realname: null as string | null,
      connection_state: "connected" as const,
      connection_state_reason: null as string | null,
      connection_state_changed_at: null as string | null,
      inserted_at: "2026-01-01T00:00:00Z",
      updated_at: "2026-01-01T00:00:00Z",
    },
  ] as unknown[],
  // #476 — a REACTIVE bump so a test can simulate a live `/networks` refetch
  // (production `networks()` is a createResource; here it's a stubbed getter).
  // Wired by the async mock factory below to a Solid signal. Tests that set
  // `.current` before wrap() never call this and see no behaviour change;
  // the no-clobber test mutates `.current` then bump()s to re-fire the
  // component's effects, so it can prove a refetch does NOT overwrite an
  // in-progress edit (rather than passing vacuously against a dead getter).
  bump: null as null | (() => void),
}));
vi.mock("../lib/networks", async () => {
  const { createSignal } = await import("solid-js");
  const [refetchVersion, setRefetchVersion] = createSignal(0);
  networksHolder.bump = () => setRefetchVersion((v) => v + 1);
  return {
    // #1861 — casemappingForSlug (lib/casemapping.ts) resolves the fold
    // through this map, so the mock has to carry it. No id is needed here:
    // an undefined lookup resolves to the `:ascii` default, which is what
    // every assertion in this file already assumed.
    networkIdBySlug: () => undefined,
    user: () => meHolder.current,
    // #211 phase 7 — the identity editor + delete-confirm read the visitor's
    // network rows (anchor nick + per-network ident/realname seed). Stub a
    // single azzurra visitor row so the editor has an anchor to target.
    // Reading `refetchVersion()` makes every tracked consumer re-run on
    // bump() — the reactive twin of a live resource refetch.
    networks: () => {
      refetchVersion();
      return networksHolder.current;
    },
    // #126 — disconnect/reconnect refetch /me; the drawer imports this via
    // lib/lifecycle. Stub so the import resolves + the verb is observable.
    refetchUser: vi.fn(),
    isAdmin: () => {
      const u = meHolder.current;
      return u?.kind === "user" && u.is_admin === true;
    },
  };
});

// #476 — the per-network identity editor defaults its target to the
// currently-focused network. The drawer reads `selectedChannel()` from
// lib/selection to resolve that default; a mutable holder lets a test pin
// the focused network (or null for "no focus → first network").
const selectedChannelHolder = vi.hoisted(() => ({
  current: null as { networkSlug: string; channelName: string; kind: string } | null,
}));
vi.mock("../lib/selection", () => ({
  selectedChannel: () => selectedChannelHolder.current,
}));

// #866 — the mute picker offers exactly the sidebar's window universe, which
// `activeWindows.windowCandidates` derives from networks × channels × query
// windows. Mocked at THAT boundary rather than by stubbing its three upstream
// stores: the drawer's contract is "whatever the shared projection returns
// becomes an option", and a test that rebuilt the projection would be
// asserting its own arithmetic.
const windowCandidatesHolder = vi.hoisted(() => ({
  current: [] as ActiveWindow[],
}));
vi.mock("../lib/activeWindows", () => ({
  windowCandidates: () => windowCandidatesHolder.current,
}));

vi.mock("../lib/push", () => ({
  enablePush: vi.fn().mockResolvedValue({ status: "enabled", subscriptionId: "sub-1" }),
  disablePush: vi.fn().mockResolvedValue(true),
  listPushDevices: vi.fn().mockResolvedValue([]),
  deletePushSubscription: vi.fn().mockResolvedValue(undefined),
  // #459 — the toggle now gates on availability up-front; default available so
  // the existing enable/disable tests exercise the live toggle path.
  pushAvailable: vi.fn(() => true),
}));

vi.mock("../lib/userSettings", async () => {
  const actual = await vi.importActual<typeof import("../lib/userSettings")>("../lib/userSettings");
  return {
    ...actual,
    getNotificationPrefs: vi.fn().mockResolvedValue(actual.DEFAULT_NOTIFICATION_PREFS),
    putNotificationPrefs: vi
      .fn()
      .mockImplementation((_t: string, prefs: unknown) => Promise.resolve(prefs)),
    getUploadTtlSeconds: vi.fn().mockResolvedValue(null),
    // issue 2347 — the drawer hydrates the ban type through the REAL
    // `banMaskPref` cache, so the REST pair is what gets stubbed.
    getBanMaskForm: vi.fn().mockResolvedValue("host"),
    putBanMaskForm: vi.fn().mockImplementation((_t: string, form: string) => Promise.resolve(form)),
    putUploadTtlSeconds: vi
      .fn()
      .mockImplementation((_t: string, seconds: number | null) => Promise.resolve(seconds)),
    // #252 — the drawer loads the vhost view on mount; stub it so the
    // "source address (vhost)" nav row renders (the sub-page's own widget
    // logic is covered in VhostSettingsPage.test.tsx).
    getVhostSettings: vi.fn().mockResolvedValue({
      available: [
        { address: "2001:db8::1", in_pool: true, granted: false, name: "pool-one.cloak" },
      ],
      selection: [],
    }),
    putVhostSelection: vi.fn().mockImplementation((_t: string, selection: string[]) =>
      Promise.resolve({
        available: [
          { address: "2001:db8::1", in_pool: true, granted: false, name: "pool-one.cloak" },
        ],
        selection,
      }),
    ),
  };
});

// UX-4 bucket M (2026-05-19) — SettingsDrawer imports the upload-TTL
// signal accessors from the orchestrator. The orchestrator's signal
// behaviour is exercised in `uploadOrchestrator.test.ts`; here
// we mock the public surface so the drawer test stays focused on
// drawer rendering + event wiring.
const uploadTtlHolder = vi.hoisted(() => ({ current: null as number | null }));
// #1883 — the confirm opt-in rides the same holder pattern as the TTL above.
// This mock lists its exports EXPLICITLY (no `importOriginal` spread), so a new
// export on `uploadOrchestrator` that the drawer calls must be added here too
// or every test in this file dies at mount with "No <name> export is defined on
// the mock" — which is how the opt-in landed 134 failures on its first run.
const uploadConfirmHolder = vi.hoisted(() => ({ current: false }));
vi.mock("../lib/uploadOrchestrator", () => ({
  loadUploadTtlSeconds: vi.fn(async () => {
    /* no-op; SettingsDrawer test asserts on the call only */
  }),
  saveUploadTtlSeconds: vi.fn(async (_t: string, seconds: number | null) => {
    uploadTtlHolder.current = seconds;
  }),
  uploadTtlSecondsValue: () => uploadTtlHolder.current,
  loadUploadConfirmEnabled: vi.fn(async () => {
    /* no-op; the drawer only has to call it */
  }),
  saveUploadConfirmEnabled: vi.fn(async (_t: string, enabled: boolean) => {
    uploadConfirmHolder.current = enabled;
  }),
  uploadConfirmEnabledValue: () => uploadConfirmHolder.current,
}));

// #392 — the share surface is now a MODAL mounted in Shell (not in the
// drawer). The drawer's share entry just flips the shared open
// signal via openShareModal(); mock it so the click is observable here
// without mounting the modal (its own behaviour lives in
// ShareSessionModal.test.tsx).
// #348 — the auto-away knob reads and writes through `lib/autoAway`.
// The store's own behaviour (load / save / wire mirror) is exercised in
// its module test; here the public surface is mocked so these cases stay
// about the CONTROL: what it offers, what it sends, and what it shows
// when the server refuses.
const autoAwayHolder = vi.hoisted(() => ({ current: null as number | null }));
// #1894 — the nick suffix is cached in this same module (it belongs to the
// auto-away FEATURE, not to the leave reasons), so its three verbs are
// mocked here with the same holder posture as the debounce above.
const awayNickSuffixHolder = vi.hoisted(() => ({ current: null as string | null }));

vi.mock("../lib/autoAway", () => ({
  loadAutoAwayDebounce: vi.fn(async () => {
    /* no-op; the drawer test asserts on the call only */
  }),
  saveAutoAwayDebounce: vi.fn(async (_t: string, seconds: number | null) => {
    autoAwayHolder.current = seconds;
  }),
  autoAwayDebounceValue: () => autoAwayHolder.current,
  loadAwayNickSuffix: vi.fn(async () => {
    /* no-op; the drawer test asserts on the call only */
  }),
  saveAwayNickSuffix: vi.fn(async (_t: string, suffix: string | null) => {
    awayNickSuffixHolder.current = suffix;
  }),
  awayNickSuffixValue: () => awayNickSuffixHolder.current,
}));

// issue 2150 — same posture as the auto-away mock above: the two
// leave-reason stores are stubbed so these cases stay about the CONTROLS.
// The holders are separate signals-in-a-box so a test can seed "already
// stored" and observe what the save sent, including the empty string that
// means "clear it".
const leaveReasonHolder = vi.hoisted(() => ({
  quitPart: null as string | null,
  autoAway: null as string | null,
  savedQuitPart: undefined as string | null | undefined,
  savedAutoAway: undefined as string | null | undefined,
  rejectQuitPart: null as string | null,
}));
vi.mock("../lib/leaveReasons", () => ({
  loadQuitPartReason: vi.fn(async () => {
    /* no-op; the drawer test asserts on the call only */
  }),
  loadAutoAwayReason: vi.fn(async () => {
    /* no-op */
  }),
  quitPartReasonValue: () => leaveReasonHolder.quitPart,
  autoAwayReasonValue: () => leaveReasonHolder.autoAway,
  saveQuitPartReason: vi.fn(async (_t: string, reason: string | null) => {
    if (leaveReasonHolder.rejectQuitPart !== null) {
      throw new Error(leaveReasonHolder.rejectQuitPart);
    }
    leaveReasonHolder.savedQuitPart = reason;
    leaveReasonHolder.quitPart = reason === "" ? null : reason;
  }),
  saveAutoAwayReason: vi.fn(async (_t: string, reason: string | null) => {
    leaveReasonHolder.savedAutoAway = reason;
    leaveReasonHolder.autoAway = reason === "" ? null : reason;
  }),
}));

const shareModalHolder = { opened: 0 };
// #462 — spread the REAL module so `SHARE_SESSION_LABEL` comes from the one
// place that declares it: a hand-written copy in the factory would be a
// fourth literal, which is the very drift the constant exists to stop. Only
// the side-effecting opener is stubbed.
vi.mock("../lib/shareModal", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/shareModal")>()),
  openShareModal: () => {
    shareModalHolder.opened += 1;
  },
}));

// #157 — the drawer mounts DeleteAccountModal as a sibling. Stub it (its
// own confirm-gate behaviour is covered in DeleteAccountModal.test.tsx);
// here we assert the drawer's gating + that clicking the entry OPENS it.
vi.mock("../DeleteAccountModal", async () => {
  const { Show } = await import("solid-js");
  return {
    default: (props: { open: boolean; onClose: () => void; confirmationText: string }) => (
      <Show when={props.open}>
        <div data-testid="delete-account-modal-stub">{props.confirmationText}</div>
      </Show>
    ),
  };
});

// #1480 — jsdom has no Web Audio, so the real `playBeep` is a silent no-op
// and the preview button would be untestable. Mocked so the preset it plays
// becomes observable.
vi.mock("../lib/beep", () => ({
  playBeep: vi.fn(),
}));

import { ApiError } from "../lib/api";
import { channelKey } from "../lib/channelKey";
import { t } from "../lib/i18n";
import { deleteAccountBody } from "../lib/lifecycle";
import { NOTIFICATION_SOUNDS } from "../lib/notificationSound";
import { SHARE_SESSION_LABEL } from "../lib/shareModal";
import { VIDEO_PROCESSING_LABEL } from "../lib/videoProcessing";
import SettingsDrawer from "../SettingsDrawer";

const wrap = (open: boolean, onClose = vi.fn()) =>
  render(() => <SettingsDrawer open={open} onClose={onClose} />);

// #460 — the settings main page is an index of nav rows; general / display /
// push (notifications) content now lives in dedicated sub-pages reached by
// tapping the owning row. Content assertions navigate into the sub-page first.
const openSub = (entryTestId: string) => fireEvent.click(screen.getByTestId(entryTestId));

beforeEach(() => {
  vi.clearAllMocks();
  // Default: no subject loaded yet — covers the pre-login / loading
  // state where me() returns null. Admin entry MUST be hidden.
  meHolder.current = null;
  uploadTtlHolder.current = null;
  autoAwayHolder.current = null;
  leaveReasonHolder.quitPart = null;
  leaveReasonHolder.autoAway = null;
  leaveReasonHolder.savedQuitPart = undefined;
  leaveReasonHolder.savedAutoAway = undefined;
  leaveReasonHolder.rejectQuitPart = null;
  subjectHolder.current = null;
  selectedChannelHolder.current = null;
  windowCandidatesHolder.current = [];
});

describe("SettingsDrawer", () => {
  it("does not render the legacy theme selector radios (#299 removed it)", () => {
    wrap(true);
    // The auto/mirc-light/irssi-dark radio selector was superseded by the
    // #75 gallery (cog → themes) and removed. It must be gone from the
    // settings main page.
    expect(screen.queryByLabelText(/mirc light/i)).toBeNull();
    expect(screen.queryByLabelText(/irssi dark/i)).toBeNull();
  });

  it("renders the #217 timestamp-format radios (default with-seconds checked)", () => {
    wrap(true);
    openSub("display-settings-entry");
    const hms = screen.getByTestId("time-format-hms") as HTMLInputElement;
    const hm = screen.getByTestId("time-format-hm") as HTMLInputElement;
    expect(hms).toBeInTheDocument();
    expect(hm).toBeInTheDocument();
    // getTimeFormat mock returns "hms" → the with-seconds radio is checked.
    expect(hms.checked).toBe(true);
    expect(hm.checked).toBe(false);
  });

  it("picking a timestamp format fires setTimeFormat", async () => {
    const timeFormat = await import("../lib/timeFormat");
    wrap(true);
    openSub("display-settings-entry");
    fireEvent.click(screen.getByTestId("time-format-hm"));
    expect(timeFormat.setTimeFormat).toHaveBeenCalledWith("hm");
  });

  // -------------------------------------------------------------------------
  // issue 2270 — the date-notation select
  // -------------------------------------------------------------------------

  it("renders the four date-notation options with auto selected", () => {
    wrap(true);
    openSub("display-settings-entry");
    const select = screen.getByTestId("date-format-select") as HTMLSelectElement;
    expect(select).toBeInTheDocument();
    expect([...select.options].map((o) => o.value)).toEqual(["auto", "dmy", "mdy", "ymd"]);
    // getDateFormat is stubbed to "auto" → that is the selected option.
    expect(select.value).toBe("auto");
  });

  it("picking a notation fires setDateFormat with the chosen key", async () => {
    const dateFormat = await import("../lib/dateFormat");
    wrap(true);
    openSub("display-settings-entry");
    const select = screen.getByTestId("date-format-select") as HTMLSelectElement;
    fireEvent.change(select, { target: { value: "dmy" } });
    expect(dateFormat.setDateFormat).toHaveBeenCalledWith("dmy");
  });

  // vjt's explicit requirement, and the one worth a real assertion: "The
  // preview has to be produced by the SAME renderer the app uses, formatting a
  // real instant — a hardcoded example string in the option label is exactly
  // the thing that keeps saying `19/08/2026` after the renderer starts
  // disagreeing with it."
  //
  // So the expectations below are COMPUTED by calling the production renderer,
  // never written out as literals: if `renderDate` changes, this test follows
  // it, and a label that stopped calling it fails.
  it("each option previews the notation through the PRODUCTION renderer", async () => {
    // A date whose day and month DIFFER, deliberately: on the 5th of May the
    // `dmy` and `mdy` previews would be the same string, and the distinctness
    // assertion below — the one that catches a single placeholder pasted into
    // all four labels — would pass while proving nothing.
    vi.useFakeTimers();
    vi.setSystemTime(new Date(2026, 8, 21, 12, 0, 0));
    try {
      const { renderDate, resolveLocale } = await import("../lib/dateFormat");
      const now = Date.now();
      const locale = resolveLocale();

      wrap(true);
      openSub("display-settings-entry");
      const select = screen.getByTestId("date-format-select") as HTMLSelectElement;
      const labelFor = (value: string): string =>
        [...select.options].find((o) => o.value === value)?.textContent ?? "";

      for (const key of ["auto", "dmy", "mdy", "ymd"] as const) {
        expect(labelFor(key)).toContain(renderDate(now, key, locale));
      }

      // The three explicit notations must render DISTINCT previews on this
      // instant. One placeholder copied into every option would satisfy the
      // `toContain` loop above for whichever key happened to match.
      const previews = ["dmy", "mdy", "ymd"].map(labelFor);
      expect(new Set(previews).size).toBe(3);
    } finally {
      vi.useRealTimers();
    }
  });

  it("issue 362 — offers no language while English is the only complete one", () => {
    wrap(true);
    openSub("display-settings-entry");
    expect(screen.queryByTestId("language-select")).toBeNull();
    expect(screen.queryByText("Changing it reloads the page.")).toBeNull();
  });

  it("issue 362 — offers the complete languages, each under its own name", async () => {
    const { storedLanguage } = await import("../lib/i18n");
    complete.push("it");
    try {
      wrap(true);
      openSub("display-settings-entry");
      const select = screen.getByTestId("language-select") as HTMLSelectElement;
      // In lower case: whether "Italiano" has a capital depends on the browser.
      expect([...select.options].map((o) => [o.value, o.textContent.toLowerCase()])).toEqual([
        ["auto", "browser language"],
        ["en", "english"],
        ["it", "italiano"],
      ]);
      expect(select.value).toBe("auto");
      expect(screen.getByText("Changing it reloads the page.")).toBeInTheDocument();
      fireEvent.change(select, { target: { value: "en" } });
      expect(storedLanguage()).toBe("en");
    } finally {
      complete.pop();
      localStorage.removeItem("cicchetto.language");
    }
  });

  it("#986 — carries NO session-lifecycle verb for the loading null subject", () => {
    // #126 retired "log out"; #986 moved detach + quit out of the drawer
    // entirely. Two doors to a destructive verb — one confirmed and one not
    // — is worse than either, so nothing lifecycle-shaped stayed behind.
    wrap(true);
    expect(screen.queryByText(/^log out$/i)).toBeNull();
    expect(screen.queryByTestId("detach-btn")).toBeNull();
    expect(screen.queryByTestId("quit-irc-btn")).toBeNull();
  });

  // issue 1982 — the drawer is the THIRD site of the issue 1831 class, and the
  // first one reached through `requestOpenSettings` rather than through an
  // `open*Modal`. A bare watch-family verb (`/notify`, `/alias`, …) reaches
  // `requestOpenSettings` with no `await` ahead of it, so Shell's tick effect
  // has already run `setSettingsOpen(true)` — and `.settings-drawer-backdrop.open`
  // takes `pointer-events: auto` with no transition — by the time the tap's
  // compat mouse events are hit-tested. They hit-test against the NEW layout,
  // the click lands on the backdrop, and the dismiss fires in the gesture that
  // opened the drawer. Symptom as reported: the draft clears and nothing opens.
  //
  // This case used to read "backdrop click fires onClose" and asserted a bare
  // click, which is the defect written down as a requirement: it is exactly the
  // click a press-armed dismiss must ignore. Replaced by the trio below rather
  // than deleted — the dismiss itself must keep working.
  describe("backdrop dismiss is armed by the press, not by the click (issue 1982)", () => {
    const backdrop = (): HTMLElement => screen.getByTestId("settings-drawer-backdrop");

    it("ignores a click the backdrop never received a pointerdown for", () => {
      const onClose = vi.fn();
      wrap(true, onClose);

      fireEvent.click(backdrop());

      expect(onClose).not.toHaveBeenCalled();
    });

    it("still dismisses on a press and release that both land on the backdrop", () => {
      const onClose = vi.fn();
      wrap(true, onClose);

      fireEvent.pointerDown(backdrop());
      fireEvent.click(backdrop());

      expect(onClose).toHaveBeenCalled();
    });

    it("a press that starts INSIDE the drawer does not dismiss on release", () => {
      const onClose = vi.fn();
      wrap(true, onClose);

      fireEvent.pointerDown(screen.getByRole("dialog", { name: /settings/i }));
      fireEvent.click(backdrop());

      expect(onClose).not.toHaveBeenCalled();
    });
  });

  it("open=true gives the drawer the .open class", () => {
    wrap(true);
    const drawer = screen.getByRole("dialog", { name: /settings/i });
    expect(drawer.classList.contains("open")).toBe(true);
  });

  it("open=false withholds the .open class", () => {
    wrap(false);
    const drawer = screen.getByRole("dialog", { name: /settings/i });
    expect(drawer.classList.contains("open")).toBe(false);
  });
});

describe("SettingsDrawer display options section (#443)", () => {
  it("groups text size, timestamp format and the colored-nicklist toggle under one section", () => {
    wrap(true);
    // #460 — the display section moved VERBATIM into the display sub-page; the
    // three controls still live grouped in ONE .settings-section-display block.
    openSub("display-settings-entry");
    const section = screen.getByTestId("settings-section-display");
    expect(section).toBeInTheDocument();
    expect(section.textContent).toContain("display options");
    expect(section.querySelector('[data-testid="font-size-M"]')).not.toBeNull();
    expect(section.querySelector('[data-testid="time-format-hms"]')).not.toBeNull();
    expect(section.querySelector('[data-testid="colored-nicklist-toggle"]')).not.toBeNull();
  });

  it("renders the colored-nicklist toggle unchecked by default", () => {
    wrap(true);
    openSub("display-settings-entry");
    const toggle = screen.getByTestId("colored-nicklist-toggle") as HTMLInputElement;
    // getColoredNicklist mock returns false → off by default (current behavior).
    expect(toggle.checked).toBe(false);
  });

  it("toggling the colored-nicklist checkbox fires setColoredNicklist(true)", async () => {
    const colorNicklist = await import("../lib/colorNicklist");
    wrap(true);
    openSub("display-settings-entry");
    fireEvent.click(screen.getByTestId("colored-nicklist-toggle"));
    expect(colorNicklist.setColoredNicklist).toHaveBeenCalledWith(true);
  });

  // #914 — the fourth fieldset. It is an append to the SAME display-options
  // section, so it must land inside that block like its three siblings.
  it("renders the hide-jump-button toggle inside the display-options section", () => {
    wrap(true);
    openSub("display-settings-entry");
    const section = screen.getByTestId("settings-section-display");
    expect(section.querySelector('[data-testid="hide-next-active-toggle"]')).not.toBeNull();
  });

  it("renders the hide-jump-button toggle unchecked by default", () => {
    wrap(true);
    openSub("display-settings-entry");
    const toggle = screen.getByTestId("hide-next-active-toggle") as HTMLInputElement;
    // getHideNextActive mock returns false → the #235 button keeps rendering
    // for anyone who never touches this row (off by default).
    expect(toggle.checked).toBe(false);
  });

  it("toggling the hide-jump-button checkbox fires setHideNextActive(true)", async () => {
    const hideNextActive = await import("../lib/hideNextActive");
    wrap(true);
    openSub("display-settings-entry");
    fireEvent.click(screen.getByTestId("hide-next-active-toggle"));
    expect(hideNextActive.setHideNextActive).toHaveBeenCalledWith(true);
  });

  // issue 2584 — the `/` menu's two settings, per DEVICE (vjt's ruling,
  // Q1). The real module, not a mock: what is asserted is what this device
  // will read back, so the next page load starts from it.
  describe("command menu (issue 2584)", () => {
    beforeEach(async () => {
      const menu = await import("../lib/commandMenu");
      menu.setCommandMenuEnabled(true);
      menu.setCommandMenuEntries(5);
    });

    it("shows the menu toggle on and five entries chosen, by default", () => {
      wrap(true);
      openSub("display-settings-entry");
      const section = screen.getByTestId("settings-section-display");
      const toggle = section.querySelector('[data-testid="command-menu-toggle"]');
      const select = section.querySelector('[data-testid="command-menu-entries-select"]');
      expect((toggle as HTMLInputElement | null)?.checked).toBe(true);
      expect((select as HTMLSelectElement | null)?.value).toBe("5");
    });

    it("sits in the options fieldset, beside the other per-device row (#1766)", () => {
      wrap(true);
      openSub("display-settings-entry");
      const fieldsetOf = (id: string) => screen.getByTestId(id).closest("fieldset");
      expect(fieldsetOf("command-menu-toggle")).toBe(fieldsetOf("hide-next-active-toggle"));
      expect(fieldsetOf("command-menu-entries-select")).toBe(fieldsetOf("hide-next-active-toggle"));
    });

    it("turning it off is remembered on this device", async () => {
      const menu = await import("../lib/commandMenu");
      wrap(true);
      openSub("display-settings-entry");
      fireEvent.click(screen.getByTestId("command-menu-toggle"));
      expect(menu.getCommandMenuEnabled()).toBe(false);
      expect(localStorage.getItem("cicchetto.commandMenu")).toBe("false");
    });

    it("choosing a number of entries is remembered on this device", async () => {
      const menu = await import("../lib/commandMenu");
      wrap(true);
      openSub("display-settings-entry");
      const select = screen.getByTestId("command-menu-entries-select") as HTMLSelectElement;
      fireEvent.change(select, { target: { value: "7" } });
      expect(menu.getCommandMenuEntries()).toBe(7);
      expect(localStorage.getItem("cicchetto.commandMenuEntries")).toBe("7");
    });

    it("offers the counts 1 to 10", () => {
      wrap(true);
      openSub("display-settings-entry");
      const select = screen.getByTestId("command-menu-entries-select") as HTMLSelectElement;
      expect(Array.from(select.options).map((o) => o.value)).toEqual([
        "1",
        "2",
        "3",
        "4",
        "5",
        "6",
        "7",
        "8",
        "9",
        "10",
      ]);
    });
  });

  // issue 2625 — the `$server` peek's opt-out, per DEVICE like the command
  // menu (whether a card fits over the window is a question about the screen).
  // The real module, so what is asserted is what this device reads back.
  describe("$server peek (issue 2625)", () => {
    beforeEach(async () => {
      (await import("../lib/serverPeek")).setServerPeekEnabled(true);
    });

    // The default itself (on) is pinned in serverPeek.test.ts; this file pins
    // that the box shows what the device has.
    it("shows the peek toggle checked where it is on, in the options fieldset", () => {
      wrap(true);
      openSub("display-settings-entry");
      const toggle = screen.getByTestId("server-peek-toggle") as HTMLInputElement;
      expect(toggle.checked).toBe(true);
      expect(toggle.closest("fieldset")).toBe(
        screen.getByTestId("command-menu-toggle").closest("fieldset"),
      );
    });

    it("shows it unchecked on a device that opted out", async () => {
      (await import("../lib/serverPeek")).setServerPeekEnabled(false);
      wrap(true);
      openSub("display-settings-entry");
      expect((screen.getByTestId("server-peek-toggle") as HTMLInputElement).checked).toBe(false);
    });

    it("turning it off is remembered on this device", async () => {
      const peek = await import("../lib/serverPeek");
      wrap(true);
      openSub("display-settings-entry");
      fireEvent.click(screen.getByTestId("server-peek-toggle"));
      expect(peek.getServerPeekEnabled()).toBe(false);
      expect(localStorage.getItem("cicchetto.serverPeek")).toBe("false");
    });

    it("the per-device blurb names it", () => {
      wrap(true);
      openSub("display-settings-entry");
      expect(screen.getByTestId("display-checkboxes-hint").textContent).toMatch(/\$server/);
    });
  });

  // #1766 part 1 — the mobile window bar toggle. Default CHECKED: the bar is
  // opt-OUT, and a dozen e2e specs address `.bottom-bar` on the strength of
  // that. It is the one SYNCED row of the three, so the click has to reach the
  // coordinator's setter (which writes through to the owner module) rather
  // than the owner module directly — the coordinator is the single PUT
  // authority.
  it("renders the mobile-window-bar toggle CHECKED by default (opt-out, not opt-in)", () => {
    wrap(true);
    openSub("display-settings-entry");
    const toggle = screen.getByTestId("show-bottom-bar-toggle") as HTMLInputElement;
    expect(toggle.checked).toBe(true);
  });

  it("unchecking the mobile-window-bar toggle writes false through the owner module", async () => {
    const showBottomBar = await import("../lib/showBottomBar");
    wrap(true);
    openSub("display-settings-entry");
    fireEvent.click(screen.getByTestId("show-bottom-bar-toggle"));
    expect(showBottomBar.setShowBottomBar).toHaveBeenCalledWith(false);
  });
});

// #1766 part 2 — vjt: "andiamo ad accorpare in un unico fieldset i checkbox
// esistenti e quello nuovo". The two RADIO groups keep their own fieldsets (a
// radio group is a fieldset by nature — the grouping is what makes the
// exclusivity legible); the three checkboxes were three one-row fieldsets with
// three legends, which is three boxes to say three sentences.
//
// The testids are the contract, not the classes: `colored-nicklist-toggle` and
// `hide-next-active-toggle` are addressed by the e2e suite, so the merge must
// be invisible to it. The classes it dissolves (`.colored-nicklist-fieldset`,
// `.hide-next-active-fieldset`) are referenced nowhere else — measured — which
// is what makes the churn free.
describe("SettingsDrawer display options — one fieldset for the checkboxes (#1766)", () => {
  const displaySection = () => screen.getByTestId("settings-section-display");

  it("puts all three checkboxes inside ONE fieldset", () => {
    wrap(true);
    openSub("display-settings-entry");

    const boxes = ["colored-nicklist-toggle", "hide-next-active-toggle", "show-bottom-bar-toggle"]
      .map((id) => screen.getByTestId(id).closest("fieldset"))
      .filter((f): f is HTMLFieldSetElement => f !== null);

    expect(boxes).toHaveLength(3);
    expect(new Set(boxes).size, "the three checkboxes must share one fieldset").toBe(1);
  });

  it("leaves the two radio groups their own fieldsets — three in total", () => {
    wrap(true);
    openSub("display-settings-entry");

    const fieldsets = Array.from(displaySection().querySelectorAll("fieldset"));
    expect(fieldsets).toHaveLength(3);
    expect(fieldsets[0]?.querySelector('[data-testid="font-size-M"]')).not.toBeNull();
    expect(fieldsets[1]?.querySelector('[data-testid="time-format-hms"]')).not.toBeNull();
    expect(fieldsets[2]?.querySelector('[data-testid="show-bottom-bar-toggle"]')).not.toBeNull();
  });

  it("keeps every pre-existing testid verbatim — the e2e suite addresses them", () => {
    wrap(true);
    openSub("display-settings-entry");
    expect(screen.getByTestId("colored-nicklist-toggle")).toBeInTheDocument();
    expect(screen.getByTestId("hide-next-active-toggle")).toBeInTheDocument();
  });

  // #2029 — the strip row lands in the same fieldset, and it is SYNCED: the
  // complaint behind it (a channel full of coloured bot output) is a property
  // of the account, identical on every device, which is #1766's own criterion
  // for choosing synced over per-device.
  it("renders the strip-formatting toggle in the display fieldset", () => {
    wrap(true);
    openSub("display-settings-entry");
    expect(screen.getByTestId("strip-formatting-toggle")).toBeInTheDocument();
  });

  // The merge hides something the legends used to keep apart: these rows do
  // NOT persist alike. Colored nicklist, the window bar and the strip toggle
  // are server-synced across devices; hide-next-active is per-device
  // localStorage (#914, and deliberately so — its complaint was a viewport).
  // Under one legend, identical-looking rows behave differently on a second
  // device, so the fieldset says which is which instead of inheriting the
  // ambiguity.
  it("says out loud that one of the rows is per-device", () => {
    wrap(true);
    openSub("display-settings-entry");
    const blurb = screen.getByTestId("display-checkboxes-hint");
    expect(blurb).toHaveClass("settings-section-blurb");
    expect(blurb.textContent).toMatch(/this device/i);
  });
});

describe("SettingsDrawer notifications section", () => {
  it("renders the master toggle + 5 prefs checkboxes + 2 whitelist inputs", () => {
    wrap(true);
    openSub("push-settings-entry");
    expect(screen.getByTestId("push-master-toggle")).toBeInTheDocument();
    expect(screen.getByTestId("pref-channel-all")).toBeInTheDocument();
    expect(screen.getByTestId("pref-channel-mentions")).toBeInTheDocument();
    expect(screen.getByTestId("pref-private-all")).toBeInTheDocument();
    expect(screen.getByTestId("pref-channels-only")).toBeInTheDocument();
    expect(screen.getByTestId("pref-nicks-only")).toBeInTheDocument();
    // #378 — the two /notify presence gates.
    expect(screen.getByTestId("pref-presence-online")).toBeInTheDocument();
    expect(screen.getByTestId("pref-presence-offline")).toBeInTheDocument();
  });

  it("toggling a presence pref PUTs the whole map with that field flipped (#378)", async () => {
    const userSettings = await import("../lib/userSettings");
    wrap(true);
    openSub("push-settings-entry");
    await waitFor(() => {
      expect(userSettings.getNotificationPrefs).toHaveBeenCalled();
    });

    fireEvent.click(screen.getByTestId("pref-presence-online"));

    await waitFor(() => {
      expect(userSettings.putNotificationPrefs).toHaveBeenCalled();
    });

    const body = (userSettings.putNotificationPrefs as ReturnType<typeof vi.fn>).mock.calls[0] as [
      string,
      Record<string, unknown>,
    ];

    // The save path is a FULL PUT, and the server's `cast_bools` requires
    // every boolean present — so the flipped field is not enough, the other
    // six have to ride along or the save 422s.
    expect(body[1]).toEqual({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      presence_online: true,
    });
  });

  it("loads prefs on mount via getNotificationPrefs", async () => {
    const userSettings = await import("../lib/userSettings");
    wrap(true);
    await waitFor(() => {
      expect(userSettings.getNotificationPrefs).toHaveBeenCalledWith("test-bearer");
    });
  });

  it("clicking master toggle calls enablePush", async () => {
    const push = await import("../lib/push");
    wrap(true);
    openSub("push-settings-entry");
    const toggle = screen.getByTestId("push-master-toggle") as HTMLInputElement;
    fireEvent.click(toggle);
    await waitFor(() => {
      expect(push.enablePush).toHaveBeenCalledWith("test-bearer");
    });
  });

  // #459 — availability discovered up-front: on a platform that cannot deliver
  // push (no Push API / iOS browser tab) the toggle is disabled and a hint
  // explains why, instead of the old click-then-fail `unsupported` banner.
  it("disables the master toggle and shows a hint when push is unavailable", async () => {
    const push = await import("../lib/push");
    vi.mocked(push.pushAvailable).mockReturnValue(false);
    try {
      wrap(true);
      openSub("push-settings-entry");
      const toggle = screen.getByTestId("push-master-toggle") as HTMLInputElement;
      expect(toggle.disabled).toBe(true);
      expect(screen.getByTestId("push-unavailable")).toBeInTheDocument();
    } finally {
      vi.mocked(push.pushAvailable).mockReturnValue(true);
    }
  });

  it("toggling a pref checkbox calls putNotificationPrefs", async () => {
    const userSettings = await import("../lib/userSettings");
    wrap(true);
    openSub("push-settings-entry");
    await waitFor(() => {
      expect(userSettings.getNotificationPrefs).toHaveBeenCalled();
    });
    fireEvent.click(screen.getByTestId("pref-channel-all"));
    await waitFor(() => {
      expect(userSettings.putNotificationPrefs).toHaveBeenCalled();
    });
    const lastCall = (userSettings.putNotificationPrefs as ReturnType<typeof vi.fn>).mock
      .calls[0] as [string, unknown];
    expect(lastCall[1]).toMatchObject({ channel_messages_all: true });
  });

  it("whitelist input is disabled when corresponding _all is true", async () => {
    const userSettings = await import("../lib/userSettings");
    (userSettings.getNotificationPrefs as ReturnType<typeof vi.fn>).mockResolvedValueOnce({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      channel_messages_all: true,
    });
    wrap(true);
    openSub("push-settings-entry");
    await waitFor(() => {
      const input = screen.getByTestId("pref-channels-only") as HTMLInputElement;
      expect(input.disabled).toBe(true);
    });
  });

  it("renders permission_denied banner when enablePush rejects", async () => {
    const push = await import("../lib/push");
    (push.enablePush as ReturnType<typeof vi.fn>).mockResolvedValueOnce({
      status: "permission_denied",
    });
    wrap(true);
    openSub("push-settings-entry");
    fireEvent.click(screen.getByTestId("push-master-toggle"));
    await waitFor(() => {
      expect(screen.getByTestId("push-banner")).toBeInTheDocument();
    });
  });
});

// #866 — the mute surface. vjt's Q5 ruled OUT a free-text field ("a long
// free-text line of channel names is bad UX") in favour of a picker over the
// conversations you actually have, with each mute rendered as its own
// removable row.
// #1480 — the notification-sound picker. Two things are load-bearing here and
// neither is the select existing: that saving the sound carries the WHOLE map
// (the endpoint is a full replace, so a partial body would 422 or reset the
// subject's other prefs), and that the preview reaches the same `playBeep`
// door the live notify path uses.
describe("SettingsDrawer notification sound — #1480", () => {
  const openPush = async () => {
    const userSettings = await import("../lib/userSettings");
    wrap(true);
    openSub("push-settings-entry");
    await waitFor(() => {
      expect(userSettings.getNotificationPrefs).toHaveBeenCalled();
    });
  };

  it("offers every preset the closed set defines, defaulting to silence", async () => {
    await openPush();

    const select = screen.getByTestId("pref-notification-sound") as HTMLSelectElement;
    // Read from the production table, not a literal list: a test that spelled
    // the presets out would keep passing while the two lists diverged, which
    // is exactly the drift that makes a picker offer a name the server 422s.
    expect([...select.options].map((o) => o.value)).toEqual([...NOTIFICATION_SOUNDS]);
    expect(select.value).toBe("none");
  });

  it("choosing a preset PUTs the whole prefs map with only the sound changed", async () => {
    const userSettings = await import("../lib/userSettings");
    await openPush();

    fireEvent.change(screen.getByTestId("pref-notification-sound"), {
      target: { value: "xp_notify" },
    });

    await waitFor(() => {
      expect(userSettings.putNotificationPrefs).toHaveBeenCalled();
    });

    const body = (userSettings.putNotificationPrefs as ReturnType<typeof vi.fn>).mock.calls[0] as [
      string,
      Record<string, unknown>,
    ];
    // The trap #1480 names outright: this endpoint is a full replace, so a
    // form that did not carry the new field would silently reset the sound
    // every time any other notification pref was saved — and vice versa.
    expect(body[1]).toEqual({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      notification_sound: "xp_notify",
    });
  });

  it("the preview plays the SELECTED preset without waiting for a message", async () => {
    const beep = await import("../lib/beep");
    await openPush();

    fireEvent.change(screen.getByTestId("pref-notification-sound"), {
      target: { value: "chime" },
    });
    await waitFor(() => {
      expect((screen.getByTestId("pref-notification-sound") as HTMLSelectElement).value).toBe(
        "chime",
      );
    });
    fireEvent.click(screen.getByTestId("pref-notification-sound-preview"));

    // Not decoration: this click is the user gesture that un-suspends the
    // AudioContext, on the surface where the choice is made. It must play what
    // is selected NOW, not the value the drawer loaded with.
    expect(beep.playBeep).toHaveBeenCalledWith("chime");
  });

  // The `/beep` verb is a SECOND writer of this key, exactly as the rail
  // picker is a second writer of `muted_targets` (#950, and see the sibling
  // test below). It holds no form, so it writes through
  // `applyNotificationSound` and feeds the shared mirror the server's echo —
  // the drawer never hears about it. A picker reading the drawer's own
  // mount-time snapshot then shows `none` to someone who just typed
  // `/beep chime`, which is the CI red this pair was written for.
  it("shows a preset another surface wrote after the drawer had already loaded", async () => {
    const { mirrorNotificationPrefs } = await import("../lib/notificationPrefs");
    const userSettings = await import("../lib/userSettings");
    await openPush();

    // What `applyNotificationSound` does on its PUT's echo — no drawer
    // re-open, no second GET, exactly as `/beep chime` leaves things.
    mirrorNotificationPrefs({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      notification_sound: "chime",
    });

    await waitFor(() => {
      expect((screen.getByTestId("pref-notification-sound") as HTMLSelectElement).value).toBe(
        "chime",
      );
    });
  });

  // The half of the defect the picker does not show, and the worse half: this
  // endpoint is a FULL replace, so a form that merges over its stale snapshot
  // writes the stale sound back. Ticking an unrelated checkbox would then
  // silently undo a `/beep` — a lost preference, not a display lag.
  it("carries a preset another surface wrote into an unrelated pref save", async () => {
    const { mirrorNotificationPrefs } = await import("../lib/notificationPrefs");
    const userSettings = await import("../lib/userSettings");
    await openPush();

    mirrorNotificationPrefs({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      notification_sound: "chime",
    });
    await waitFor(() => {
      expect((screen.getByTestId("pref-notification-sound") as HTMLSelectElement).value).toBe(
        "chime",
      );
    });

    fireEvent.click(screen.getByTestId("pref-channel-all"));
    await waitFor(() => {
      expect(userSettings.putNotificationPrefs).toHaveBeenCalled();
    });

    const body = (userSettings.putNotificationPrefs as ReturnType<typeof vi.fn>).mock.calls[0] as [
      string,
      Record<string, unknown>,
    ];
    expect(body[1]).toEqual({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      notification_sound: "chime",
      channel_messages_all: true,
    });
  });
});

describe("SettingsDrawer muted conversations — #866", () => {
  // #1038 — the stored key is the composite ChannelKey. Built with the
  // production `channelKey` so these tests speak the app's grammar; the SHAPE
  // itself is pinned in `channelKey`'s suite and `IdentifierTest`, not here.
  const SBIFFO = channelKey("azzurra", "#Sbiffo");
  const ALICE = channelKey("azzurra", "alice");

  const optionValues = (): string[] =>
    [...(screen.getByTestId("pref-mute-picker") as HTMLSelectElement).options].map((o) => o.value);

  const lastPutPrefs = async (): Promise<Record<string, unknown>> => {
    const userSettings = await import("../lib/userSettings");
    const calls = (userSettings.putNotificationPrefs as ReturnType<typeof vi.fn>).mock.calls;
    const last = calls[calls.length - 1] as [string, Record<string, unknown>];
    return last[1];
  };

  const openPush = async () => {
    const userSettings = await import("../lib/userSettings");
    wrap(true);
    openSub("push-settings-entry");
    await waitFor(() => {
      expect(userSettings.getNotificationPrefs).toHaveBeenCalled();
    });
  };

  beforeEach(() => {
    windowCandidatesHolder.current = [
      { networkSlug: "azzurra", channelName: "#Sbiffo", kind: "channel" },
      { networkSlug: "azzurra", channelName: "alice", kind: "query" },
    ];
  });

  it("offers the conversations you are in, keyed by network + folded name", async () => {
    await openPush();

    // "#Sbiffo" is offered under its composite key — the network plus the
    // FOLDED name, which is what gets stored and what the predicate compares
    // against — while the option still READS as the operator typed it, with
    // the network appended so two networks can be told apart.
    expect(optionValues()).toEqual(["", "azzurra #sbiffo", "azzurra alice"]);
    expect(screen.getByRole("option", { name: "#Sbiffo — azzurra" })).toBeInTheDocument();
  });

  // issue 2509 — the sidebar's encrypted windows are cycle candidates, but
  // their mute is their peer's: the picker offers no `$e2e:` row.
  it("offers no encrypted window: its mute is its peer's", async () => {
    windowCandidatesHolder.current = [
      { networkSlug: "azzurra", channelName: "alice", kind: "query" },
      { networkSlug: "azzurra", channelName: "$e2e:bob", kind: "encrypted" },
    ];

    await openPush();

    expect(optionValues()).toEqual(["", "azzurra alice"]);
  });

  it("offers the same conversation on two networks TWICE, one row each (#1038)", async () => {
    windowCandidatesHolder.current = [
      { networkSlug: "azzurra", channelName: "#grappa", kind: "channel" },
      { networkSlug: "libera", channelName: "#Grappa", kind: "channel" },
    ];

    await openPush();

    // This test used to assert the OPPOSITE — it pinned #866 Q5's collapse,
    // where the two networks shared one key and offering the name twice would
    // have promised a per-network mute the store could not keep. vjt reversed
    // that on 2026-08-08: the store now keeps exactly that promise, so the
    // collapse became the bug and this assertion is inverted deliberately.
    expect(optionValues()).toEqual(["", "azzurra #grappa", "libera #grappa"]);
    // Each option names its network, which is the only thing distinguishing
    // two rows that would otherwise read identically.
    expect(screen.getByRole("option", { name: "#grappa — azzurra" })).toBeInTheDocument();
    expect(screen.getByRole("option", { name: "#Grappa — libera" })).toBeInTheDocument();
  });

  it("picking a conversation persists a permanent mute and adopts the server echo", async () => {
    await openPush();

    fireEvent.change(screen.getByTestId("pref-mute-picker"), { target: { value: SBIFFO } });

    await waitFor(async () => {
      expect(await lastPutPrefs()).toMatchObject({
        muted_targets: { [SBIFFO]: { until: null } },
      });
    });
    // The row appears because the PUT's echo came back, not because the click
    // optimistically drew it: the mock echoes what it was sent, and the store
    // rule is that cic adopts the server's normalized map.
    await waitFor(() => {
      expect(screen.getByTestId(`pref-muted-${SBIFFO}`)).toBeInTheDocument();
    });
  });

  it("drops an already-muted conversation from the picker", async () => {
    const userSettings = await import("../lib/userSettings");
    (userSettings.getNotificationPrefs as ReturnType<typeof vi.fn>).mockResolvedValueOnce({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      muted_targets: { [SBIFFO]: { until: null } },
    });

    await openPush();

    await waitFor(() => {
      expect(optionValues()).toEqual(["", ALICE]);
    });
  });

  it("the × removes just that mute and leaves the others stored", async () => {
    const userSettings = await import("../lib/userSettings");
    (userSettings.getNotificationPrefs as ReturnType<typeof vi.fn>).mockResolvedValueOnce({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      muted_targets: { [SBIFFO]: { until: null }, [ALICE]: { until: null } },
    });

    await openPush();
    await waitFor(() => {
      expect(screen.getByTestId(`pref-muted-${SBIFFO}`)).toBeInTheDocument();
    });

    fireEvent.click(screen.getByLabelText("Unmute #sbiffo on azzurra"));

    await waitFor(async () => {
      expect(await lastPutPrefs()).toMatchObject({ muted_targets: { [ALICE]: { until: null } } });
    });
    // The removed key is ABSENT, not present-with-a-falsy-value: the predicate
    // decides on key presence alone.
    expect((await lastPutPrefs()).muted_targets).not.toHaveProperty(SBIFFO);
  });

  it("disables the picker when every conversation is already muted", async () => {
    const userSettings = await import("../lib/userSettings");
    (userSettings.getNotificationPrefs as ReturnType<typeof vi.fn>).mockResolvedValueOnce({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      muted_targets: { [SBIFFO]: { until: null }, [ALICE]: { until: null } },
    });

    await openPush();

    await waitFor(() => {
      expect((screen.getByTestId("pref-mute-picker") as HTMLSelectElement).disabled).toBe(true);
    });
  });

  it("tolerates a server response with no muted_targets at all", async () => {
    const userSettings = await import("../lib/userSettings");
    const legacy = { ...userSettings.DEFAULT_NOTIFICATION_PREFS };
    delete legacy.muted_targets;
    (userSettings.getNotificationPrefs as ReturnType<typeof vi.fn>).mockResolvedValueOnce(legacy);

    await openPush();

    expect(optionValues()).toEqual(["", SBIFFO, ALICE]);
    expect(screen.queryByTestId("pref-muted-list")).toBeNull();
  });

  // #950 — the drawer stays MOUNTED across open/close and loaded its prefs
  // once, at mount. That was safe while it was the only writer of
  // `muted_targets`; the rail picker is a second one, and it feeds the shared
  // mirror the server's echo. A list still reading the drawer's private
  // snapshot then shows a mute set that is missing what the operator just did
  // — this list is the GLOBAL view, so that is a lie, and it is the exact
  // shape the #950 e2e caught (one PUT, 200, and no row).
  it("shows a mute another surface wrote after the drawer had already loaded (#950)", async () => {
    const { mirrorNotificationPrefs } = await import("../lib/notificationPrefs");
    const userSettings = await import("../lib/userSettings");
    await openPush();

    // What `applyConversationMute` does on its PUT's echo — no drawer re-open,
    // no second GET, exactly as the rail leaves things.
    mirrorNotificationPrefs({
      ...userSettings.DEFAULT_NOTIFICATION_PREFS,
      muted_targets: { [SBIFFO]: { until: null } },
    });

    await waitFor(() => {
      expect(screen.getByTestId(`pref-muted-${SBIFFO}`)).toBeInTheDocument();
    });
    // ...and the picker stops offering what is now muted, from the same map.
    await waitFor(() => {
      expect(optionValues()).toEqual(["", ALICE]);
    });
  });

  // #950 — this list is the GLOBAL view of every mute, and from now on the
  // entries are not all alike: the rail picker writes time-boxed ones. A row
  // that renders a snooze exactly like a permanent mute lies about when the
  // conversation comes back.
  describe("a snoozed row is distinguishable from a permanent one (#950)", () => {
    const NOW_SECONDS = 1_800_000_000;

    beforeEach(() => {
      vi.useFakeTimers();
      vi.setSystemTime(NOW_SECONDS * 1000);
    });

    afterEach(() => {
      vi.useRealTimers();
    });

    const openWithMutes = async (
      muted: Record<string, { until: number | null }>,
    ): Promise<void> => {
      const userSettings = await import("../lib/userSettings");
      (userSettings.getNotificationPrefs as ReturnType<typeof vi.fn>).mockResolvedValueOnce({
        ...userSettings.DEFAULT_NOTIFICATION_PREFS,
        muted_targets: muted,
      });
      await openPush();
    };

    it("shows how long a snooze has left", async () => {
      await openWithMutes({ [SBIFFO]: { until: NOW_SECONDS + 3_600 } });

      await waitFor(() => {
        expect(screen.getByTestId(`pref-muted-until-${SBIFFO}`)).toHaveTextContent("1h 0m");
      });
    });

    it("shows nothing of the kind for a permanent mute", async () => {
      await openWithMutes({ [SBIFFO]: { until: null } });

      await waitFor(() => {
        expect(screen.getByTestId(`pref-muted-${SBIFFO}`)).toBeInTheDocument();
      });
      expect(screen.queryByTestId(`pref-muted-until-${SBIFFO}`)).toBeNull();
    });
  });
});

// V6 visitor-parity: the NOTIFICATIONS + theme surface is subject-
// agnostic — identical for visitor and user. This describe block pins
// that invariant: if a visitor-gated branch ever sneaks into the push /
// prefs / theme chrome (e.g. "hide push toggle for visitors") the
// assertions below break loudly. The drawer DOES read getSubject() for
// the subject-gated affordances (issue #43 logout split, share-session,
// admin entry) — those have their own describe blocks; this one asserts
// everything ELSE stays the same. Seeds the visitor into the mocked
// `subjectHolder` (the source getSubject() actually reads — a localStorage
// seed is inert under the auth mock), so the surface is exercised as a
// real visitor, not the null/loading fallback.
describe("SettingsDrawer (visitor subject)", () => {
  beforeEach(() => {
    subjectHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "anon-vjt",
    };
  });

  it("renders the same notifications surface for visitor as for user", () => {
    wrap(true);
    openSub("push-settings-entry");
    expect(screen.getByTestId("push-master-toggle")).toBeInTheDocument();
    expect(screen.getByTestId("pref-channel-all")).toBeInTheDocument();
    expect(screen.getByTestId("pref-channel-mentions")).toBeInTheDocument();
    expect(screen.getByTestId("pref-private-all")).toBeInTheDocument();
    expect(screen.getByTestId("pref-channels-only")).toBeInTheDocument();
    expect(screen.getByTestId("pref-nicks-only")).toBeInTheDocument();
  });

  it("loads notification prefs on mount for visitor (server returns 200, no 403 gate)", async () => {
    const userSettings = await import("../lib/userSettings");
    wrap(true);
    await waitFor(() => {
      expect(userSettings.getNotificationPrefs).toHaveBeenCalledWith("test-bearer");
    });
  });

  it("clicking master toggle calls enablePush for visitor (no client-side hide)", async () => {
    const push = await import("../lib/push");
    wrap(true);
    openSub("push-settings-entry");
    fireEvent.click(screen.getByTestId("push-master-toggle"));
    await waitFor(() => {
      expect(push.enablePush).toHaveBeenCalledWith("test-bearer");
    });
  });

  it("#986 — the loading null subject sees no lifecycle affordance here", () => {
    wrap(true);
    // #126 retired "log out"; #986 moved quit to the rail. (#299 removed the
    // theme radio selector.)
    expect(screen.queryByTestId("quit-irc-btn")).toBeNull();
    expect(screen.queryByText(/^log out$/i)).toBeNull();
  });
});

// #986 — the M-7 admin console entry is GONE from the drawer. It was an
// exact duplicate of the rail's 🔧 admin action: same `isAdmin()` gate, same
// `setSelectedChannel({ kind: "admin" })` payload, same destination. The gate
// itself did not disappear — RailActions.test.tsx owns its polarity now — so
// what is left to assert here is that no second door survived, for ANY
// subject class, including the admin who is the only one who ever saw it.
describe("SettingsDrawer (#986 — the duplicate admin console entry is gone)", () => {
  it("withholds an admin entry even from an admin (the rail 🔧 is the one door)", () => {
    meHolder.current = {
      kind: "user",
      id: "u1",
      name: "vjt",
      is_admin: true,
      inserted_at: "x",
    };
    wrap(true);
    expect(screen.queryByTestId("admin-console-entry")).toBeNull();
    expect(screen.queryByText(/admin console/i)).toBeNull();
  });
});

describe("SettingsDrawer (bucket L — chrome polish)", () => {
  it("renders × close button in the header (desktop parity)", () => {
    wrap(true, vi.fn());
    expect(screen.getByTestId("settings-drawer-close")).toBeInTheDocument();
  });

  it("clicking × close fires onClose", () => {
    const onClose = vi.fn();
    wrap(true, onClose);
    fireEvent.click(screen.getByTestId("settings-drawer-close"));
    expect(onClose).toHaveBeenCalled();
  });

  it("renders bottom done button (mobile thumb-reach)", () => {
    wrap(true, vi.fn());
    expect(screen.getByTestId("settings-drawer-done")).toBeInTheDocument();
  });

  it("clicking done fires onClose", () => {
    const onClose = vi.fn();
    wrap(true, onClose);
    fireEvent.click(screen.getByTestId("settings-drawer-done"));
    expect(onClose).toHaveBeenCalled();
  });
});

// UX-4 bucket M (2026-05-19) — upload-TTL fieldset migrated out of
// ComposeBox. Server-pref (integer seconds) round-trips via the
// orchestrator's REST wrapper; cic translates to/from host token at
// this boundary.
describe("SettingsDrawer (bucket M — upload-TTL fieldset)", () => {
  it("renders the upload-TTL select with the active host's ladder", () => {
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("upload-ttl-select") as HTMLSelectElement;
    expect(select).toBeInTheDocument();
    const opts = Array.from(select.querySelectorAll("option")).map((o) => o.value);
    // "" = use site default; rest mirror activeHost().ttlOptions.
    // UX-6-B2 (2026-05-21): activeHost() defaults to embeddedHost
    // (values: "3600" | "43200" | "86400" | "259200" — integer
    // seconds strings). Pre-B2 default was litterboxHost ("1h" etc).
    expect(opts).toContain("");
    expect(opts).toContain("3600");
    expect(opts).toContain("86400");
  });

  // #206 — the "use site default" option must render the default TTL's
  // human-readable label (embeddedHost's 86400s entry → "24 hours"), not
  // the raw seconds value. The label is looked up from the SAME
  // ttlOptions ladder the other options use — no bespoke formatter.
  it("renders the site-default option with a human label, not raw seconds", () => {
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("upload-ttl-select") as HTMLSelectElement;
    const defaultOpt = Array.from(select.querySelectorAll("option")).find((o) => o.value === "");
    expect(defaultOpt).toBeDefined();
    // embeddedHost.defaultTtl === "86400", whose ttlOptions label is "24 hours".
    expect(defaultOpt?.textContent).toContain("24 hours");
    expect(defaultOpt?.textContent).not.toContain("86400");
  });

  // #170 — the fieldset is type-agnostic (class upload-ttl-fieldset,
  // control "upload duration", server stores plain integer seconds), so
  // the legend must read "upload retention", not "image upload retention"
  // (multi-type uploads on the roadmap). Locks the rename against regression.
  it("labels the fieldset 'upload retention' (type-agnostic legend)", () => {
    wrap(true);
    openSub("general-settings-entry");
    const legend = screen.getByText("upload retention");
    expect(legend).toBeInTheDocument();
    expect(legend.tagName).toBe("LEGEND");
    expect(legend.closest("fieldset")).toHaveClass("upload-ttl-fieldset");
  });

  // #1227 — the visible "upload duration:" text was a second name for a
  // control the legend already names, and on a phone it squeezed the select
  // off the drawer's right edge. It is the accessible name that has to
  // survive the visual cleanup: a <legend> names the GROUP, not the control,
  // so dropping the text without a replacement would leave the select
  // nameless for a screen reader. Both halves are asserted here because
  // nothing guarded either before.
  it("drops the visible 'upload duration:' text but keeps the select's accessible name", () => {
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("upload-ttl-select");
    expect(select).toHaveAccessibleName("upload duration");
    expect(screen.queryByText(/upload duration:/)).toBeNull();
  });

  it("loads the server preference on mount", async () => {
    const orch = await import("../lib/uploadOrchestrator");
    wrap(true);
    await waitFor(() => {
      expect(orch.loadUploadTtlSeconds).toHaveBeenCalledWith("test-bearer");
    });
  });

  it("reflects the cached preference in the select value", () => {
    // 86_400 = 24h. UX-6-B2: embeddedHost's "24h" entry has
    // `value: "86400"` (integer-seconds string, mirrors server-side
    // allowed_ttl_seconds whitelist).
    uploadTtlHolder.current = 86_400;
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("upload-ttl-select") as HTMLSelectElement;
    expect(select.value).toBe("86400");
  });

  it("selecting an option PUTs the matching seconds", async () => {
    const orch = await import("../lib/uploadOrchestrator");
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("upload-ttl-select") as HTMLSelectElement;
    // UX-6-B2: embeddedHost option value is "3600" (integer-seconds).
    fireEvent.change(select, { target: { value: "3600" } });
    await waitFor(() => {
      expect(orch.saveUploadTtlSeconds).toHaveBeenCalledWith("test-bearer", 3600);
    });
  });

  it("selecting 'use site default' PUTs null (clear preference)", async () => {
    const orch = await import("../lib/uploadOrchestrator");
    uploadTtlHolder.current = 3600;
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("upload-ttl-select") as HTMLSelectElement;
    fireEvent.change(select, { target: { value: "" } });
    await waitFor(() => {
      expect(orch.saveUploadTtlSeconds).toHaveBeenCalledWith("test-bearer", null);
    });
  });
});

// issue 2157 — the client-side video-processing switch. Deliberately NOT
// mocked: `videoProcessing.ts` IS localStorage, jsdom gives us a real one, and
// a mock here would make the device-local claim untestable — the whole point
// of the pref is WHERE it is written.
describe("SettingsDrawer (issue 2157 — video processing switch)", () => {
  beforeEach(() => {
    localStorage.clear();
  });

  it("renders the toggle UNCHECKED on a browser that has never touched it (issue 2173)", () => {
    wrap(true);
    openSub("general-settings-entry");
    const toggle = screen.getByTestId("video-processing-toggle") as HTMLInputElement;
    expect(toggle.checked).toBe(false);
  });

  it("reflects a stored ON", () => {
    localStorage.setItem("cicchetto.videoProcessing", "true");
    wrap(true);
    openSub("general-settings-entry");
    expect((screen.getByTestId("video-processing-toggle") as HTMLInputElement).checked).toBe(true);
  });

  it("writes DEVICE-LOCAL: localStorage moves and no server write is made", async () => {
    const orch = await import("../lib/uploadOrchestrator");
    // Seeded ON so the click under test is the OFF write — the direction that
    // actually disables the transcode, and the one worth proving stays local.
    localStorage.setItem("cicchetto.videoProcessing", "true");
    wrap(true);
    openSub("general-settings-entry");
    const toggle = screen.getByTestId("video-processing-toggle");

    fireEvent.click(toggle);

    expect(localStorage.getItem("cicchetto.videoProcessing")).toBe("false");
    expect((toggle as HTMLInputElement).checked).toBe(false);
    // The load-bearing half of "device-local": nothing went to the account.
    // The two account-scoped writers reachable from this page are the upload
    // pair; a synced pref would have gone through the displayPrefs PUT, which
    // this drawer only ever reaches through its `syncedSet*` setters.
    expect(orch.saveUploadTtlSeconds).not.toHaveBeenCalled();
    expect(orch.saveUploadConfirmEnabled).not.toHaveBeenCalled();
  });

  // From the shipped default, not from a seeded OFF: since #2173 that IS the
  // state every new browser is in, so this is the opt-IN an operator who hits
  // the over-cap refusal performs.
  it("turns ON from the default", () => {
    wrap(true);
    openSub("general-settings-entry");
    fireEvent.click(screen.getByTestId("video-processing-toggle"));
    expect(localStorage.getItem("cicchetto.videoProcessing")).toBe("true");
  });

  // #2173 option A — the orchestrator's over-cap refusal QUOTES this label so
  // the operator is sent to a control they can actually find. Same shape, and
  // the same reason, as SHARE_SESSION_LABEL above: two surfaces rendering one
  // name from one constant is the only arrangement in which they cannot come
  // to disagree. This pins the checkbox half; the refusal half is pinned in
  // uploadOrchestrator.test.ts, also against the constant.
  it("labels the switch with the exported name the over-cap refusal quotes", () => {
    wrap(true);
    openSub("general-settings-entry");
    const label = screen.getByTestId("video-processing-toggle").closest("label");
    expect(label).toHaveTextContent(VIDEO_PROCESSING_LABEL);
  });

  // The copy has to price the switch, not just describe it: off means big
  // clips are REFUSED rather than shrunk, and the length limit binds anyway.
  // All three facts share one sentence because issue 1993's blurb-shape test
  // (below) allows exactly one full stop per blurb on this page.
  it("the hint states the cost and the scope, not only the benefit", () => {
    wrap(true);
    openSub("general-settings-entry");
    const hint = screen.getByTestId("video-processing-hint");
    expect(hint).toHaveTextContent(/refused instead of shrunk/i);
    expect(hint).toHaveTextContent(/length limit still applies/i);
    expect(hint).toHaveTextContent(/this device only/i);
  });

  // Structural, and deliberately narrow. The claim is that the toggle does not
  // inherit the upload fieldset's HOST gate (`ttlOptions.length > 0`), and the
  // honest way to prove that here is that it lives in a fieldset of its own,
  // outside that one. It is NOT proven by rendering a ladder-less host: both
  // shipped hosts (embedded, litterbox) carry a ladder, so that case cannot be
  // built from production code and is not asserted.
  it("lives in its own fieldset, outside the host-gated upload one", () => {
    wrap(true);
    openSub("general-settings-entry");
    const own = screen.getByTestId("video-processing-toggle").closest("fieldset");
    const uploadFieldset = screen.getByTestId("upload-ttl-select").closest("fieldset");

    expect(own).toHaveClass("video-processing-fieldset");
    expect(own).not.toBe(uploadFieldset);
    expect(uploadFieldset?.contains(screen.getByTestId("video-processing-toggle"))).toBe(false);
    const legend = screen.getByText("video processing");
    expect(legend.tagName).toBe("LEGEND");
    expect(legend.closest("fieldset")).toBe(own);
  });
});

// Session-sharing — the share entry mirrors what the server actually
// mints. #1306 widened that to a user subject, so the entry shows for
// BOTH kinds; the exclusions left are #363's incognito visitor (whose
// session must not be portable) and the not-yet-loaded subject.
describe("SettingsDrawer (share entry — every subject but incognito)", () => {
  it("shows share-session entry when subject is a user (#1306)", () => {
    // Pre-#1306 this asserted the opposite, because the mint 403'd a
    // password subject. It does not any more, and a client-side gate that
    // outlives the server one is a feature hidden by accident.
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    wrap(true);
    expect(screen.getByTestId("share-session-entry")).toBeInTheDocument();
  });

  it("hides share-session entry for an incognito visitor (#363)", () => {
    // The ONLY subject-shaped exclusion left after #1306 — and it had no
    // unit witness before, only an e2e one.
    subjectHolder.current = { kind: "visitor", id: "v1", nick: "alice", incognito: true };
    wrap(true);
    expect(screen.queryByTestId("share-session-entry")).toBeNull();
  });

  it("shows share-session entry when subject is a visitor", () => {
    subjectHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "alice",
    };
    wrap(true);
    expect(screen.getByTestId("share-session-entry")).toBeInTheDocument();
  });

  it("shows the identity section (general sub-page) + share button (main) when subject is a visitor", () => {
    subjectHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "alice",
    };
    wrap(true);
    // #460 — the share entry STAYS on the main page (split out of the old
    // isVisitor block); the identity card MOVED into the general sub-page.
    expect(screen.getByTestId("share-session-entry")).toBeInTheDocument();
    openSub("general-settings-entry");
    // #335 identity card stays; #392 dropped the share wrapper card — the
    // share entry is now a bare muted-subtitle button.
    expect(screen.getByTestId("settings-section-identity")).toBeInTheDocument();
  });

  it("hides share-session entry when subject is not loaded", () => {
    subjectHolder.current = null;
    wrap(true);
    expect(screen.queryByTestId("share-session-entry")).toBeNull();
  });

  it("clicking the share-session entry opens the share modal (#392)", () => {
    subjectHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "alice",
    };
    shareModalHolder.opened = 0;
    wrap(true);
    // Rendering the drawer must NOT open the modal — only the click does.
    expect(shareModalHolder.opened).toBe(0);

    fireEvent.click(screen.getByTestId("share-session-entry"));

    expect(shareModalHolder.opened).toBe(1);
  });
});

// #462 — the affordance/copy layer #460's skeleton pass deliberately left
// undone. Three of its six items are copy the operator reads BEFORE acting,
// so they are asserted on meaning (does the sentence say the thing) rather
// than on wording, and on consumption (is the shared source actually worn)
// rather than on a duplicated literal.
describe("SettingsDrawer (#462 — share entry copy)", () => {
  const VISITOR = { kind: "visitor" as const, id: "v1", nick: "alice" };

  it("wears the shared label instead of its own spelling of it", () => {
    subjectHolder.current = VISITOR;
    wrap(true);
    expect(screen.getByTestId("share-session-entry")).toHaveTextContent(SHARE_SESSION_LABEL);
  });

  it("says something new in the subtitle rather than repeating the label", () => {
    // The pre-#462 pair was "share session" over "open this session on
    // another device": the subtitle carried the name and the label carried a
    // different one. With the label fixed, a subtitle that merely restates it
    // spends a line saying nothing.
    subjectHolder.current = VISITOR;
    wrap(true);
    const subtitle = screen
      .getByTestId("share-session-entry")
      .querySelector(".settings-share-button-subtitle");
    const text = subtitle?.textContent ?? "";
    expect(text).not.toBe("");
    expect(text).not.toContain(SHARE_SESSION_LABEL);
  });
});

describe("SettingsDrawer (#462 — upload retention explains itself)", () => {
  it("answers the three questions the select cannot", () => {
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    wrap(true);
    openSub("general-settings-entry");
    const hint = screen.getByTestId("upload-ttl-hint").textContent ?? "";
    // How long an upload survives, that this is a preference OVER the host
    // default, and that it is not retroactive. The last one is the fact a
    // user cannot guess and the only one with a wrong assumption behind it.
    expect(hint).toMatch(/delete/i);
    expect(hint).toMatch(/default/i);
    expect(hint).toMatch(/already uploaded/i);
  });
});

describe("SettingsDrawer (#462 — delete account says what it destroys)", () => {
  const shows = (subject: NonNullable<typeof subjectHolder.current>) => {
    subjectHolder.current = subject;
    meHolder.current =
      subject.kind === "user"
        ? { kind: "user", id: "u1", name: "alice", is_admin: false, inserted_at: "2026-01-01" }
        : {
            kind: "visitor",
            id: "v1",
            nick: "vjt",
            expires_at: "2099-01-01T00:00:00Z",
            registered: true,
          };
    wrap(true);
  };

  it("carries the body computed for a registered user", () => {
    shows({ kind: "user", id: "u1", name: "alice" });
    expect(screen.getByTestId("delete-account-hint")).toHaveTextContent(deleteAccountBody());
  });

  it("carries the body computed for a registered visitor", () => {
    shows({ kind: "visitor", id: "v1", nick: "vjt", registered: true });
    expect(screen.getByTestId("delete-account-hint")).toHaveTextContent(deleteAccountBody());
  });

  it("says nothing where the button is not offered", () => {
    // An admin never sees the button; a description of a door that is not
    // there is worse than silence.
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    meHolder.current = {
      kind: "user",
      id: "u1",
      name: "alice",
      is_admin: true,
      inserted_at: "2026-01-01",
    };
    wrap(true);
    expect(screen.queryByTestId("delete-account-btn")).toBeNull();
    expect(screen.queryByTestId("delete-account-hint")).toBeNull();
  });
});

// Issue #43 / #126 / #986 — the session-lifecycle verbs are no longer this
// component's. `detach` (leave cic, KEEP the bouncer) and `quit` (park every
// network and go offline) are rail-actions entries behind the shared confirm
// modal; RailActions.test.tsx owns their gating, their wiring and — the point
// of #986 — the three per-subject modal bodies. What survives here is the
// guard that no drawer copy stayed armed differently from the rail copy, for
// any of the three subject classes.
describe("SettingsDrawer (#986 — the lifecycle verbs left the drawer)", () => {
  const CLASSES = [
    { name: "registered user", subject: { kind: "user" as const, id: "u1", name: "alice" } },
    {
      name: "registered visitor",
      subject: { kind: "visitor" as const, id: "v1", nick: "vjt", registered: true },
    },
    {
      name: "ephemeral visitor",
      subject: { kind: "visitor" as const, id: "v2", nick: "guest" },
    },
  ];

  for (const c of CLASSES) {
    it(`withholds detach + quit from a ${c.name} (both moved to the rail)`, () => {
      subjectHolder.current = c.subject;
      wrap(true);
      expect(screen.queryByTestId("detach-btn")).toBeNull();
      expect(screen.queryByTestId("quit-irc-btn")).toBeNull();
      // #126 relics, still retired.
      expect(screen.queryByText(/^log out$/i)).toBeNull();
      expect(screen.queryByTestId("disconnect-btn")).toBeNull();
      expect(screen.queryByTestId("reconnect-btn")).toBeNull();
    });
  }

  it("never tears anything down — the drawer holds no teardown path at all", async () => {
    const auth = await import("../lib/auth");
    const quit = await import("../lib/quit");
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    wrap(true);
    // No two-tap arm to walk, and nothing else in the drawer may substitute
    // for one: opening it must not reach logout / park-all by any route.
    expect(auth.logout).not.toHaveBeenCalled();
    expect(quit.quitAll).not.toHaveBeenCalled();
  });
});

// #126 — a registered (NickServ-identified) visitor is a persistent
// identity, so it gets the SAME persistent-identity verbs as a user
// (detach + disconnect ⇄ reconnect) PLUS the universal quit. The
// disconnect/reconnect button face follows the whereis-derived
// `connected` flag from /me. (#986 — detach + quit themselves moved to the
// rail; what this describe still owns is the registered visitor's per-network
// identity editor and the retired-toggle guard.)
describe("SettingsDrawer (#126 — registered-visitor drawer surface)", () => {
  beforeEach(() => {
    subjectHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "vjt",
      registered: true,
    };
  });

  it("#211 phase 6 — NO disconnect/reconnect toggle", () => {
    meHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "vjt",
      expires_at: "2099-01-01T00:00:00Z",
      registered: true,
    };
    wrap(true);
    // The disconnect ⇄ reconnect toggle is RETIRED — per-network
    // park/reconnect lives on the home page now (ruling D).
    expect(screen.queryByTestId("disconnect-btn")).toBeNull();
    expect(screen.queryByTestId("reconnect-btn")).toBeNull();
    expect(screen.queryByText(/^log out$/i)).toBeNull();
  });

  it("#211 phase 7 — identity editor seeds from the selected (only) network row, two-tap apply calls api.updateNetworkIdentity", async () => {
    const api = await import("../lib/api");
    meHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "vjt",
      expires_at: "2099-01-01T00:00:00Z",
      registered: true,
    };
    // Seed the anchor network row's identity fields.
    networksHolder.current = [
      {
        kind: "visitor" as const,
        id: 1,
        slug: "azzurra",
        nick: "vjt",
        ident: "grp" as string | null,
        realname: "Seed Name" as string | null,
        connection_state: "connected" as const,
        connection_state_reason: null as string | null,
        connection_state_changed_at: null as string | null,
        inserted_at: "2026-01-01T00:00:00Z",
        updated_at: "2026-01-01T00:00:00Z",
      },
    ];
    wrap(true);
    openSub("general-settings-entry");

    // Fields seed from the anchor network row on open.
    const nickInput = screen.getByLabelText(/^nick$/i) as HTMLInputElement;
    const identInput = screen.getByLabelText(/^ident$/i) as HTMLInputElement;
    const realnameInput = screen.getByLabelText(/real name/i) as HTMLInputElement;
    expect(nickInput.value).toBe("vjt");
    expect(identInput.value).toBe("grp");
    expect(realnameInput.value).toBe("Seed Name");

    // Edit + two-tap apply (arm, then confirm).
    fireEvent.input(nickInput, { target: { value: "vjt2" } });
    fireEvent.input(identInput, { target: { value: "newid" } });
    fireEvent.input(realnameInput, { target: { value: "New Name" } });
    const applyBtn = screen.getByTestId("settings-identity-apply");
    fireEvent.click(applyBtn); // arm
    fireEvent.click(applyBtn); // confirm

    await waitFor(() => {
      expect(api.updateNetworkIdentity).toHaveBeenCalledWith("test-bearer", "azzurra", {
        nick: "vjt2",
        ident: "newid",
        realname: "New Name",
      });
    });
  });

  it("#476 — identity editor IS shown for a user subject (visitor-gate relic removed)", () => {
    meHolder.current = {
      kind: "user",
      id: "u1",
      name: "alice",
      is_admin: false,
      inserted_at: "2026-06-29T00:00:00Z",
    };
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    // A user carries per-network identity on the GET /networks rows (both
    // subjects converged, ruling A). Seed a single USER network row.
    networksHolder.current = [
      {
        kind: "user" as const,
        id: 1,
        slug: "bahamut-test",
        nick: "vjt-grappa",
        ident: "grp" as string | null,
        realname: "Real Name" as string | null,
        connection_state: "connected" as const,
        connection_state_reason: null as string | null,
        connection_state_changed_at: null as string | null,
        inserted_at: "2026-01-01T00:00:00Z",
        updated_at: "2026-01-01T00:00:00Z",
      },
    ];
    wrap(true);
    expect(screen.getByTestId("general-settings-entry")).toHaveTextContent(
      "upload retention and per-network identity",
    );
    // #476 — the visitor-only gate (retired premise: "users have no
    // per-network identity") is gone; the editor shows for a user too, seeded
    // from the user's network row.
    openSub("general-settings-entry");
    expect(screen.getByTestId("settings-section-identity")).toBeInTheDocument();
    expect((screen.getByLabelText(/^nick$/i) as HTMLInputElement).value).toBe("vjt-grappa");
  });
});

// #497 — general sub-page: identity outranks the rarely-touched upload knob,
// and a one-option network picker is noise (hidden entirely on a single
// network — the common visitor case).
describe("SettingsDrawer (#497 — general ordering + single-network selector)", () => {
  const userMe = {
    kind: "user" as const,
    id: "u1",
    name: "alice",
    is_admin: false,
    inserted_at: "2026-06-29T00:00:00Z",
  };
  const netRow = (id: number, slug: string, nick: string) => ({
    kind: "user" as const,
    id,
    slug,
    nick,
    ident: null as string | null,
    realname: null as string | null,
    connection_state: "connected" as const,
    connection_state_reason: null as string | null,
    connection_state_changed_at: null as string | null,
    inserted_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
  });

  it("renders the identity section BEFORE the upload-retention fieldset", () => {
    meHolder.current = userMe;
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    networksHolder.current = [netRow(1, "bahamut-test", "vjt-grappa")];
    wrap(true);
    openSub("general-settings-entry");

    const identity = screen.getByTestId("settings-section-identity");
    const upload = screen.getByTestId("upload-ttl-select");
    // Identity is what a user looks for; upload retention is a rarely-touched
    // knob — identity must precede it (upload FOLLOWS identity in the DOM).
    expect(
      identity.compareDocumentPosition(upload) & Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy();
  });

  it("hides the whole Network row when the subject holds exactly one network", () => {
    meHolder.current = userMe;
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    networksHolder.current = [netRow(1, "bahamut-test", "vjt-grappa")];
    wrap(true);
    openSub("general-settings-entry");

    // The identity editor still renders (nick/realname/ident fields) …
    expect(screen.getByTestId("settings-section-identity")).toBeInTheDocument();
    // … but a one-option picker is noise: neither the <select> nor the
    // static network label is rendered (the whole row is gone).
    expect(screen.queryByTestId("settings-identity-network-select")).toBeNull();
    expect(screen.queryByTestId("settings-identity-network-label")).toBeNull();
  });

  it("shows the Network selector when the subject holds more than one network", () => {
    meHolder.current = userMe;
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    networksHolder.current = [netRow(1, "bahamut-test", "vjt-grappa"), netRow(2, "azzurra", "vjt")];
    wrap(true);
    openSub("general-settings-entry");

    expect(screen.getByTestId("settings-identity-network-select")).toBeInTheDocument();
    // The "Network" label is reinstated alongside the picker (the `for`
    // association restored — no dangling label when the row IS shown).
    expect(screen.getByText("Network")).toBeInTheDocument();
  });
});

describe("SettingsDrawer delete-account gating (#157)", () => {
  it("registered NON-admin user → shows the delete-account entry", () => {
    meHolder.current = {
      kind: "user",
      id: "u1",
      name: "alice",
      is_admin: false,
      inserted_at: "2026-06-29T00:00:00Z",
    };
    wrap(true);
    expect(screen.getByTestId("delete-account-btn")).toBeInTheDocument();
  });

  it("admin user → WITHHOLDS the delete-account entry (issue #157: not for admins)", () => {
    meHolder.current = {
      kind: "user",
      id: "u1",
      name: "admin",
      is_admin: true,
      inserted_at: "2026-06-29T00:00:00Z",
    };
    wrap(true);
    expect(screen.queryByTestId("delete-account-btn")).toBeNull();
  });

  it("registered visitor → shows the delete-account entry", () => {
    meHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "vjt",
      expires_at: "2026-06-30T00:00:00Z",
      registered: true,
    };
    wrap(true);
    expect(screen.getByTestId("delete-account-btn")).toBeInTheDocument();
  });

  it("anon visitor → WITHHOLDS the delete-account entry (quit-only)", () => {
    meHolder.current = {
      kind: "visitor",
      id: "v2",
      nick: "guest",
      expires_at: "2026-06-30T00:00:00Z",
      registered: false,
    };
    wrap(true);
    expect(screen.queryByTestId("delete-account-btn")).toBeNull();
  });

  it("null subject (loading) → WITHHOLDS the delete-account entry", () => {
    meHolder.current = null;
    wrap(true);
    expect(screen.queryByTestId("delete-account-btn")).toBeNull();
  });

  it("clicking the entry opens the confirm modal seeded with the account name", () => {
    meHolder.current = {
      kind: "user",
      id: "u1",
      name: "alice",
      is_admin: false,
      inserted_at: "2026-06-29T00:00:00Z",
    };
    wrap(true);
    expect(screen.queryByTestId("delete-account-modal-stub")).toBeNull();
    fireEvent.click(screen.getByTestId("delete-account-btn"));
    const stub = screen.getByTestId("delete-account-modal-stub");
    expect(stub).toBeInTheDocument();
    expect(stub).toHaveTextContent("alice");
  });
});

// #252 — the vhost settings sub-page nav. The drawer owns the
// main↔vhost page signal + the load/save wiring; the sub-page widget
// (bucketing, toggle, tap→PUT, NAME render) is covered in
// VhostSettingsPage.test.tsx. Here we assert the drawer-level nav.
describe("SettingsDrawer (#252 — vhost sub-page nav)", () => {
  it("shows the vhost nav row on the main page once the view loads", async () => {
    wrap(true);
    await waitFor(() => {
      expect(screen.getByTestId("vhost-settings-entry")).toBeInTheDocument();
    });
  });

  it("clicking the nav row enters the sub-page and hides the main content", async () => {
    wrap(true);
    await waitFor(() => screen.getByTestId("vhost-settings-entry"));
    fireEvent.click(screen.getByTestId("vhost-settings-entry"));
    await waitFor(() => {
      expect(screen.getByTestId("vhost-subpage")).toBeInTheDocument();
    });
    // #460 — main-page chrome (a stable index nav row) is gone while on the
    // sub-page. (The notifications toggle now lives in its own push sub-page,
    // so it is no longer a main-page marker.)
    expect(screen.queryByTestId("themes-settings-entry")).toBeNull();
  });

  it("the sub-page back button returns to the main page", async () => {
    wrap(true);
    await waitFor(() => screen.getByTestId("vhost-settings-entry"));
    fireEvent.click(screen.getByTestId("vhost-settings-entry"));
    await waitFor(() => screen.getByTestId("vhost-subpage"));
    fireEvent.click(screen.getByTestId("vhost-back"));
    await waitFor(() => {
      expect(screen.getByTestId("themes-settings-entry")).toBeInTheDocument();
    });
    expect(screen.queryByTestId("vhost-subpage")).toBeNull();
  });

  it("tapping a vhost (customize ON) PUTs the selection through the drawer", async () => {
    const userSettings = await import("../lib/userSettings");
    wrap(true);
    await waitFor(() => screen.getByTestId("vhost-settings-entry"));
    fireEvent.click(screen.getByTestId("vhost-settings-entry"));
    await waitFor(() => screen.getByTestId("vhost-subpage"));
    // Empty selection → customize starts OFF; turn it ON to reveal the sections.
    fireEvent.click(screen.getByTestId("vhost-customize-toggle"));
    fireEvent.click(screen.getByTestId("vhost-option-2001:db8::1"));
    await waitFor(() => {
      expect(userSettings.putVhostSelection).toHaveBeenCalledWith("test-bearer", ["2001:db8::1"]);
    });
  });

  it("says a refused selection in words", async () => {
    const userSettings = await import("../lib/userSettings");
    vi.mocked(userSettings.putVhostSelection).mockRejectedValueOnce(
      new ApiError(422, "forbidden_vhost"),
    );
    wrap(true);
    await waitFor(() => screen.getByTestId("vhost-settings-entry"));
    fireEvent.click(screen.getByTestId("vhost-settings-entry"));
    fireEvent.click(await screen.findByTestId("vhost-customize-toggle"));
    fireEvent.click(screen.getByTestId("vhost-option-2001:db8::1"));

    await waitFor(() => {
      expect(screen.getByTestId("vhost-error")).toHaveTextContent(t("apiError.forbiddenVhost"));
    });
  });
});

describe("SettingsDrawer — IRC keyboard toggle removed (#177)", () => {
  beforeEach(() => localStorage.clear());

  // #177 removed the custom on-screen IRC keyboard (failed experiment;
  // gestures replaced it). The per-device opt-in toggle is gone, so there
  // is no longer any way to enable the widget. Negative assertion paired
  // with a positive twin (the notifications master toggle, a stable
  // settings row) so a testid typo can't silently green the absence.
  it("no longer offers an IRC keyboard toggle (native keyboard is the only input)", () => {
    const { queryByTestId } = wrap(true);
    // #460 — positive twin is a stable main-page index row (the push toggle
    // moved into its own sub-page).
    expect(queryByTestId("themes-settings-entry")).not.toBeNull();
    expect(queryByTestId("irc-keyboard-toggle")).toBeNull();
  });
});

// #460 — the settings main page is now an INDEX of nav rows; general
// (upload-retention + identity), display (text size / timestamp / colored
// nicklist), and push (notifications) content moved into dedicated sub-pages
// reached by tapping the owning row. This block pins the index IA + the
// index↔sub-page↔back navigation; the per-page content assertions live in the
// sub-page-specific describes above (navigate-then-assert).
describe("SettingsDrawer (#460 — settings index)", () => {
  const rowIds = (container: HTMLElement): (string | null)[] =>
    Array.from(container.querySelectorAll(".settings-nav-row")).map((el) =>
      el.getAttribute("data-testid"),
    );

  it("renders the index nav rows in order; the vhost row appends LAST once its view loads", async () => {
    const { container } = wrap(true);
    // The always-present index rows, in the #460 order (perform right after
    // aliases; source-address last).
    expect(rowIds(container)).toEqual([
      "general-settings-entry",
      "display-settings-entry",
      "themes-settings-entry",
      "push-settings-entry",
      "watchlists-settings-entry",
      "ignores-settings-entry",
      "aliases-settings-entry",
      "perform-settings-entry",
    ]);
    // The vhost row is gated on the async view load; it appends at the end.
    await waitFor(() => expect(screen.getByTestId("vhost-settings-entry")).toBeInTheDocument());
    expect(rowIds(container)).toEqual([
      "general-settings-entry",
      "display-settings-entry",
      "themes-settings-entry",
      "push-settings-entry",
      "watchlists-settings-entry",
      "ignores-settings-entry",
      "aliases-settings-entry",
      "perform-settings-entry",
      "vhost-settings-entry",
    ]);
  });

  it("every index nav row carries a non-empty subtitle (self-explaining index)", async () => {
    const { container } = wrap(true);
    // Wait for the async vhost row so all nine rows are present.
    await waitFor(() => screen.getByTestId("vhost-settings-entry"));
    const rows = Array.from(container.querySelectorAll(".settings-nav-row"));
    expect(rows.length).toBe(9);
    for (const row of rows) {
      const subtitle = row.querySelector(".settings-nav-row-subtitle");
      expect(subtitle).not.toBeNull();
      expect((subtitle?.textContent ?? "").trim().length).toBeGreaterThan(0);
    }
  });

  it("#476 — the general subtitle omits identity when there are no networks (no false promise)", () => {
    // No networks (loading / empty-bind account): the general page shows only
    // the host-gated upload retention — identity needs a network row to edit —
    // so the subtitle must NOT promise identity the subject can't reach.
    networksHolder.current = [];
    wrap(true);
    const sub = screen
      .getByTestId("general-settings-entry")
      .querySelector(".settings-nav-row-subtitle");
    expect(sub?.textContent).toContain("upload retention");
    expect(sub?.textContent).not.toContain("identity");
  });

  it("#476 — the general subtitle names per-network identity whenever there are networks (any subject)", () => {
    // The editor is subject-agnostic now (visitor-gate relic removed); the
    // subtitle promises identity for a USER with a network too, driven by the
    // presence of a Network row, not the subject class.
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    networksHolder.current = [
      {
        kind: "user" as const,
        id: 1,
        slug: "bahamut-test",
        nick: "vjt-grappa",
        ident: null as string | null,
        realname: null as string | null,
        connection_state: "connected" as const,
        connection_state_reason: null as string | null,
        connection_state_changed_at: null as string | null,
        inserted_at: "2026-01-01T00:00:00Z",
        updated_at: "2026-01-01T00:00:00Z",
      },
    ];
    wrap(true);
    const sub = screen
      .getByTestId("general-settings-entry")
      .querySelector(".settings-nav-row-subtitle");
    expect(sub?.textContent).toContain("upload retention");
    expect(sub?.textContent).toContain("per-network identity");
  });

  it("tapping the display row opens the display sub-page; back returns to the index", () => {
    wrap(true);
    openSub("display-settings-entry");
    expect(screen.getByTestId("settings-section-display")).toBeInTheDocument();
    // The index chrome is replaced while on the sub-page.
    expect(screen.queryByTestId("themes-settings-entry")).toBeNull();
    fireEvent.click(screen.getByTestId("display-back"));
    expect(screen.getByTestId("themes-settings-entry")).toBeInTheDocument();
    expect(screen.queryByTestId("settings-section-display")).toBeNull();
  });

  it("tapping the notifications row opens the push sub-page; back returns to the index", () => {
    wrap(true);
    openSub("push-settings-entry");
    expect(screen.getByTestId("push-master-toggle")).toBeInTheDocument();
    expect(screen.queryByTestId("themes-settings-entry")).toBeNull();
    fireEvent.click(screen.getByTestId("push-back"));
    expect(screen.getByTestId("themes-settings-entry")).toBeInTheDocument();
    expect(screen.queryByTestId("push-master-toggle")).toBeNull();
  });

  it("tapping the general row opens the general sub-page (visitor: identity + upload retention); back returns", () => {
    subjectHolder.current = { kind: "visitor", id: "v1", nick: "alice" };
    networksHolder.current = [
      {
        kind: "visitor" as const,
        id: 1,
        slug: "azzurra",
        nick: "alice",
        ident: null as string | null,
        realname: null as string | null,
        connection_state: "connected" as const,
        connection_state_reason: null as string | null,
        connection_state_changed_at: null as string | null,
        inserted_at: "2026-01-01T00:00:00Z",
        updated_at: "2026-01-01T00:00:00Z",
      },
    ];
    wrap(true);
    openSub("general-settings-entry");
    expect(screen.getByTestId("settings-section-identity")).toBeInTheDocument();
    expect(screen.getByTestId("upload-ttl-select")).toBeInTheDocument();
    expect(screen.queryByTestId("themes-settings-entry")).toBeNull();
    fireEvent.click(screen.getByTestId("general-back"));
    expect(screen.getByTestId("themes-settings-entry")).toBeInTheDocument();
    expect(screen.queryByTestId("settings-section-identity")).toBeNull();
  });

  it("a pending deep-link request lands the drawer directly on that sub-page (index deep-links survive)", async () => {
    // The deep-link machinery (requestSettingsPage → consume on open) is
    // unchanged by #460; assert it still lands the drawer on a sub-page (here
    // the NEW push page) instead of the index.
    const nav = await import("../lib/settingsNav");
    nav.requestSettingsPage("push");
    wrap(true);
    await waitFor(() => expect(screen.getByTestId("push-master-toggle")).toBeInTheDocument());
    expect(screen.queryByTestId("themes-settings-entry")).toBeNull();
  });

  it("the share entry + done stay on the main index page (not moved into a sub-page)", () => {
    subjectHolder.current = { kind: "visitor", id: "v1", nick: "alice" };
    wrap(true);
    // These affordances live BELOW the index on the main page. (#986 — quit
    // used to be asserted here too; it is a rail entry now.)
    expect(screen.getByTestId("share-session-entry")).toBeInTheDocument();
    expect(screen.getByTestId("settings-drawer-done")).toBeInTheDocument();
  });

  // Issue 1974 — the running-vs-deployed bundle readout. The ruling that
  // decided this issue is about REACHABILITY, so that is what these pin: the
  // four cells' contents belong to `BundleReadout.test.tsx`.
  it("issue 1974 — the bundle readout renders on the main index with NO subject at all (ungated)", () => {
    // `beforeEach` leaves `meHolder`/`subjectHolder` null: no user, no admin.
    // A readout behind either gate finds nothing here — which is precisely
    // the `AdminDebugTab` posture the ruling rejected, because the population
    // served a stale service-worker cache is ordinary PWA users.
    wrap(true);
    expect(screen.getByTestId("settings-build")).toBeInTheDocument();
    // All four cells, not just the card: a mounted-but-empty readout would
    // satisfy the line above and answer none of the question.
    expect(screen.getByTestId("settings-build-running-version")).toBeInTheDocument();
    expect(screen.getByTestId("settings-build-running-hash")).toBeInTheDocument();
    expect(screen.getByTestId("settings-build-deployed-version")).toBeInTheDocument();
    expect(screen.getByTestId("settings-build-deployed-hash")).toBeInTheDocument();
  });

  it("issue 1974 — a visitor sees the bundle readout too (not a user-kind gate either)", () => {
    subjectHolder.current = { kind: "visitor", id: "v1", nick: "alice" };
    wrap(true);
    expect(screen.getByTestId("settings-build")).toBeInTheDocument();
  });

  it("issue 1974 — the readout belongs to the index: a sub-page replaces it, back restores it", () => {
    wrap(true);
    expect(screen.getByTestId("settings-build")).toBeInTheDocument();
    openSub("display-settings-entry");
    expect(screen.queryByTestId("settings-build")).toBeNull();
    fireEvent.click(screen.getByTestId("display-back"));
    expect(screen.getByTestId("settings-build")).toBeInTheDocument();
  });
});

// #476 / #478 — the per-network identity editor is available to BOTH subjects
// (the visitor-only gate was a relic of the retired "users have no per-network
// identity" premise) and targets the SELECTED network row rather than the
// lowest-id "anchor" (the #478 relic). A row-factory keeps the many-network
// fixtures readable.
describe("SettingsDrawer (#476/#478 — per-network identity, both subjects)", () => {
  type Kind = "user" | "visitor";
  const netRow = (
    kind: Kind,
    id: number,
    slug: string,
    nick: string,
    ident = "",
    realname = "",
  ) => ({
    kind,
    id,
    slug,
    nick,
    ident: (ident === "" ? null : ident) as string | null,
    realname: (realname === "" ? null : realname) as string | null,
    connection_state: "connected" as const,
    connection_state_reason: null as string | null,
    connection_state_changed_at: null as string | null,
    inserted_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
  });

  const seedUser = () => {
    meHolder.current = {
      kind: "user",
      id: "u1",
      name: "alice",
      is_admin: false,
      inserted_at: "2026-06-29T00:00:00Z",
    };
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
  };

  it("#476/#497 — a single network hides the whole network row; the editor still targets the sole net", () => {
    seedUser();
    networksHolder.current = [netRow("user", 1, "bahamut-test", "vjt-grappa", "grp", "Real")];
    wrap(true);
    openSub("general-settings-entry");
    // #497 — a one-option picker is noise: no selector AND no static label
    // (the earlier #476 static label is gone; the whole row is hidden).
    expect(screen.queryByTestId("settings-identity-network-select")).toBeNull();
    expect(screen.queryByTestId("settings-identity-network-label")).toBeNull();
    // …but the identity editor still renders and seeds from the sole network.
    expect((screen.getByLabelText(/^nick$/i) as HTMLInputElement).value).toBe("vjt-grappa");
  });

  it("#476/#478 — >1 network renders a selector; picking one re-seeds fields + targets it on apply", async () => {
    const api = await import("../lib/api");
    seedUser();
    networksHolder.current = [
      netRow("user", 1, "azzurra", "nick-a", "id-a", "Real A"),
      netRow("user", 2, "libera", "nick-b", "id-b", "Real B"),
    ];
    // No focus → default to the FIRST network (azzurra), NOT a lowest-id anchor
    // decision baked into a helper — the selector owns the choice now.
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("settings-identity-network-select") as HTMLSelectElement;
    expect(select).toBeInTheDocument();
    expect(select.value).toBe("azzurra");
    const nick = screen.getByLabelText(/^nick$/i) as HTMLInputElement;
    expect(nick.value).toBe("nick-a");

    // Switch target → fields re-seed from the newly-selected row.
    fireEvent.change(select, { target: { value: "libera" } });
    expect(nick.value).toBe("nick-b");
    expect((screen.getByLabelText(/^ident$/i) as HTMLInputElement).value).toBe("id-b");
    expect((screen.getByLabelText(/real name/i) as HTMLInputElement).value).toBe("Real B");

    // Apply PATCHes the SELECTED network's slug (libera), not the first.
    // issue 1993 — the merged apply only calls an endpoint whose value CHANGED
    // (one gesture must not cost more reconnects than the two buttons it
    // replaced), so the edit below is what makes this apply reach the wire at
    // all. What it proves is unchanged: the PATCH carries `libera`.
    fireEvent.input(nick, { target: { value: "nick-b2" } });
    const applyBtn = screen.getByTestId("settings-identity-apply");
    fireEvent.click(applyBtn);
    fireEvent.click(applyBtn);
    await waitFor(() => {
      expect(api.updateNetworkIdentity).toHaveBeenCalledWith("test-bearer", "libera", {
        nick: "nick-b2",
        ident: "id-b",
        realname: "Real B",
      });
    });
  });

  it("#476 — the editor defaults its target to the currently-focused network", () => {
    seedUser();
    networksHolder.current = [
      netRow("user", 1, "azzurra", "nick-a"),
      netRow("user", 2, "libera", "nick-b"),
    ];
    selectedChannelHolder.current = { networkSlug: "libera", channelName: "#x", kind: "channel" };
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("settings-identity-network-select") as HTMLSelectElement;
    expect(select.value).toBe("libera");
    expect((screen.getByLabelText(/^nick$/i) as HTMLInputElement).value).toBe("nick-b");
  });

  it("#476 — general sub-page hides identity entirely when there are no networks", () => {
    meHolder.current = null;
    subjectHolder.current = null;
    networksHolder.current = [];
    wrap(true);
    // The general row still opens (upload retention is host-gated, present).
    openSub("general-settings-entry");
    expect(screen.queryByTestId("settings-section-identity")).toBeNull();
  });

  it("#476 — a same-target /networks refetch does not clobber an in-progress nick edit", () => {
    // The load-bearing reason the re-seed effect uses on(selectedIdentitySlug)
    // (slug-only tracking) + the identitySeeded latch: a background /networks
    // refetch of the SAME target must not overwrite half-typed fields. A naive
    // createEffect tracking networks() would re-seed on every refetch and this
    // test would go red — which is exactly the regression it guards.
    seedUser();
    networksHolder.current = [netRow("user", 1, "bahamut-test", "vjt-grappa", "grp", "Real")];
    wrap(true);
    openSub("general-settings-entry");
    const nick = screen.getByLabelText(/^nick$/i) as HTMLInputElement;
    expect(nick.value).toBe("vjt-grappa");

    // User starts editing the nick.
    fireEvent.input(nick, { target: { value: "half-typed" } });
    expect(nick.value).toBe("half-typed");

    // A live /networks refetch lands for the SAME slug with a different
    // server-side nick — the exact race the design survives.
    networksHolder.current = [netRow("user", 1, "bahamut-test", "server-renamed", "grp", "Real")];
    networksHolder.bump?.();

    // The edit is preserved: the refetch did NOT re-seed the field.
    expect(nick.value).toBe("half-typed");
  });

  it("#478 — visitor delete-confirm uses the SELECTED network's nick, not the lowest-id anchor", () => {
    meHolder.current = {
      kind: "visitor",
      id: "v1",
      nick: "ignored",
      expires_at: "2099-01-01T00:00:00Z",
      registered: true,
    };
    subjectHolder.current = { kind: "visitor", id: "v1", nick: "ignored", registered: true };
    // Lowest-id would pick id=1 (nick-a). Focus id=2 (azzurra2 → nick-b): the
    // confirm text must follow the SELECTION, proving the anchor pick is dead.
    networksHolder.current = [
      netRow("visitor", 1, "azzurra", "nick-a"),
      netRow("visitor", 2, "azzurra2", "nick-b"),
    ];
    selectedChannelHolder.current = { networkSlug: "azzurra2", channelName: "#x", kind: "channel" };
    wrap(true);
    fireEvent.click(screen.getByTestId("delete-account-btn"));
    const stub = screen.getByTestId("delete-account-modal-stub");
    expect(stub).toHaveTextContent("nick-b");
    expect(stub).not.toHaveTextContent("nick-a");
  });
});

// ---------------------------------------------------------------------------
// #348 — auto-away debounce control (General)
// ---------------------------------------------------------------------------
//
// One control, three states, per vjt's ruling: a preset ladder, an
// explicit "never", and a custom entry for a value no ladder can guess.
// The interesting cases are the seams between them — picking "custom"
// must not write anything on its own, and a stored value that matches no
// preset must still be visible rather than silently rendering as the
// nearest option.

// #1766 part 3 — vjt: "da general togliamo il label 'mark me away after' che
// e' gia' incluso nel titolo del fieldset 'auto-away'". He is right: the
// <legend> already says it and the blurb below spells the behaviour out in
// full. The catch is that the <label> WRAPPED the <select>, so it was the
// select's accessible name — deleting the string alone leaves the control
// nameless. Same cure #1227 applied to the upload-duration select next door:
// keep the <label> as the row's flex box, move the naming onto the control.
describe("SettingsDrawer — the redundant auto-away label (#1766)", () => {
  it("no longer prints 'mark me away after' anywhere in the general sub-page", () => {
    wrap(true);
    openSub("general-settings-entry");
    const page = screen.getByTestId("general-subpage");
    expect(page.textContent).not.toMatch(/mark me away after/i);
  });

  it("keeps the fieldset's own legend, which is what already said it", () => {
    wrap(true);
    openSub("general-settings-entry");
    const fieldset = screen.getByTestId("auto-away-select").closest("fieldset");
    expect(fieldset?.querySelector("legend")?.textContent).toMatch(/auto-away/i);
  });

  // THE assertion. A bare deletion of the string passes the first test and
  // strands `[data-testid="auto-away-select"]` with no accessible name at all.
  it("leaves the select an accessible name", () => {
    wrap(true);
    openSub("general-settings-entry");
    const byName = screen.getByLabelText(/auto-away/i);
    expect(byName).toBe(screen.getByTestId("auto-away-select"));
  });
});

describe("SettingsDrawer — auto-away debounce (#348)", () => {
  it("offers the presets, an off entry and a custom entry", () => {
    wrap(true);
    openSub("general-settings-entry");
    const select = screen.getByTestId("auto-away-select") as HTMLSelectElement;
    const opts = Array.from(select.querySelectorAll("option")).map((o) => o.value);

    expect(opts).toContain(""); // use site default
    expect(opts).toContain("off");
    expect(opts).toContain("custom");
    expect(opts).toContain("600");
  });

  // issue 2359 — the site-default entry carries the number the SERVER
  // sends (`serverSettings()`), and only that: never a copy kept in cic,
  // which would print a stale number the day the admin moves it.
  const siteDefaultOption = (): HTMLOptionElement | undefined =>
    Array.from(
      (screen.getByTestId("auto-away-select") as HTMLSelectElement).querySelectorAll("option"),
    ).find((o) => o.value === "");

  const pushSiteDefault = async (seconds: number | null): Promise<void> => {
    const { applyServerSettings } = await import("../lib/serverSettings");
    applyServerSettings({
      upload: {
        active_host: "embedded",
        image_per_file_cap_bytes: 10 * 1024 * 1024,
        video_per_file_cap_bytes: 50 * 1024 * 1024,
        document_per_file_cap_bytes: 10 * 1024 * 1024,
        audio_per_file_cap_bytes: 25 * 1024 * 1024,
        global_cap_bytes: 10 * 1024 * 1024 * 1024,
        per_user_cap_bytes: 1024 * 1024 * 1024,
        per_visitor_cap_bytes: 100 * 1024 * 1024,
        video_max_duration_seconds: 120,
      },
      http_host_aliases: [],
      auto_away: seconds === null ? null : { default_debounce_seconds: seconds },
    });
  };

  afterEach(async () => {
    const { setServerSettings } = await import("../lib/serverSettings");
    setServerSettings(null);
  });

  it("names no number on the site-default option while the server has said none", async () => {
    await pushSiteDefault(null);
    wrap(true);
    openSub("general-settings-entry");

    expect(siteDefaultOption()?.textContent).toBe("use site default");
  });

  it("names the server's site default, and follows a live change to it", async () => {
    await pushSiteDefault(600);
    wrap(true);
    openSub("general-settings-entry");

    expect(siteDefaultOption()?.textContent).toBe("use site default (10 minutes)");

    // The admin moves it while the drawer is open: the next
    // server_settings_changed re-labels the entry, no reload.
    await pushSiteDefault(0);
    await waitFor(() => {
      expect(siteDefaultOption()?.textContent).toBe("use site default (off)");
    });
  });

  it("loads the stored preference on mount", async () => {
    const store = await import("../lib/autoAway");
    wrap(true);
    await waitFor(() => {
      expect(store.loadAutoAwayDebounce).toHaveBeenCalledWith("test-bearer");
    });
  });

  it("reflects a stored preset in the select", () => {
    autoAwayHolder.current = 300;
    wrap(true);
    openSub("general-settings-entry");
    expect((screen.getByTestId("auto-away-select") as HTMLSelectElement).value).toBe("300");
  });

  it("shows OFF as its own entry, not as the default one", () => {
    autoAwayHolder.current = 0;
    wrap(true);
    openSub("general-settings-entry");
    expect((screen.getByTestId("auto-away-select") as HTMLSelectElement).value).toBe("off");
  });

  it("picking a preset saves those seconds", async () => {
    const store = await import("../lib/autoAway");
    wrap(true);
    openSub("general-settings-entry");
    fireEvent.change(screen.getByTestId("auto-away-select"), { target: { value: "1800" } });
    await waitFor(() => {
      expect(store.saveAutoAwayDebounce).toHaveBeenCalledWith("test-bearer", 1800);
    });
  });

  it("picking never saves 0, the off sentinel", async () => {
    const store = await import("../lib/autoAway");
    wrap(true);
    openSub("general-settings-entry");
    fireEvent.change(screen.getByTestId("auto-away-select"), { target: { value: "off" } });
    await waitFor(() => {
      expect(store.saveAutoAwayDebounce).toHaveBeenCalledWith("test-bearer", 0);
    });
  });

  it("picking the site default clears the preference", async () => {
    const store = await import("../lib/autoAway");
    autoAwayHolder.current = 300;
    wrap(true);
    openSub("general-settings-entry");
    fireEvent.change(screen.getByTestId("auto-away-select"), { target: { value: "" } });
    await waitFor(() => {
      expect(store.saveAutoAwayDebounce).toHaveBeenCalledWith("test-bearer", null);
    });
  });

  // "custom" is a MODE, not a value: it reveals the input and waits. A
  // write here would persist whatever the input happened to be seeded
  // with, which is not something the user asked for.
  it("picking custom reveals the input and writes nothing yet", async () => {
    const store = await import("../lib/autoAway");
    wrap(true);
    openSub("general-settings-entry");
    fireEvent.change(screen.getByTestId("auto-away-select"), { target: { value: "custom" } });

    expect(screen.getByTestId("auto-away-custom-input")).toBeInTheDocument();
    expect(store.saveAutoAwayDebounce).not.toHaveBeenCalled();
  });

  it("committing a custom value saves that number", async () => {
    const store = await import("../lib/autoAway");
    wrap(true);
    openSub("general-settings-entry");
    fireEvent.change(screen.getByTestId("auto-away-select"), { target: { value: "custom" } });

    const input = screen.getByTestId("auto-away-custom-input") as HTMLInputElement;
    fireEvent.input(input, { target: { value: "45" } });
    fireEvent.click(screen.getByTestId("auto-away-custom-save"));

    await waitFor(() => {
      expect(store.saveAutoAwayDebounce).toHaveBeenCalledWith("test-bearer", 45);
    });
  });

  // A value stored from another client (or a future, wider ladder) has to
  // remain visible and editable — collapsing it onto the nearest preset
  // would misreport what the bouncer is actually waiting.
  it("shows a stored non-preset value in the custom input", () => {
    autoAwayHolder.current = 47;
    wrap(true);
    openSub("general-settings-entry");

    expect((screen.getByTestId("auto-away-select") as HTMLSelectElement).value).toBe("custom");
    expect((screen.getByTestId("auto-away-custom-input") as HTMLInputElement).value).toBe("47");
  });

  it("surfaces the server's refusal instead of pretending it saved", async () => {
    const store = await import("../lib/autoAway");
    vi.mocked(store.saveAutoAwayDebounce).mockRejectedValueOnce(
      new ApiError(422, "validation_failed"),
    );

    wrap(true);
    openSub("general-settings-entry");
    fireEvent.change(screen.getByTestId("auto-away-select"), { target: { value: "1800" } });

    await waitFor(() => {
      expect(screen.getByTestId("auto-away-error")).toHaveTextContent(
        t("apiError.validationFailedThe"),
      );
    });
  });
});

// ---------------------------------------------------------------------------
// issue 2150 — the two remembered leave reasons (General)
// ---------------------------------------------------------------------------
//
// Two free-text inputs with the same contract, so the same questions get
// asked of both: does a stored value show, does typing reach the store,
// does an EMPTIED box clear rather than send a string, and does a refusal
// surface instead of being swallowed.
//
// The clearing case is the one that earns its keep. `""` and "no default"
// are the same state on the server, so cic must post the empty box rather
// than skip the call — a control that did nothing on an empty field would
// leave the user unable to remove a message they had set.
//
// issue 2181 moved the TRIGGER and nothing else: the `save` buttons are gone
// and both fields commit on blur, with Enter as the keyboard commit, the way
// the notification allow-lists already did. The four cases above are asked of
// the new trigger rather than deleted — they were never about the button.

describe("SettingsDrawer — leave reasons (issue 2150, issue 2181)", () => {
  it("hydrates both stores when the drawer opens with a token", async () => {
    const store = await import("../lib/leaveReasons");
    wrap(true);
    openSub("general-settings-entry");

    await waitFor(() => {
      expect(store.loadQuitPartReason).toHaveBeenCalledWith("test-bearer");
      expect(store.loadAutoAwayReason).toHaveBeenCalledWith("test-bearer");
    });
  });

  it("shows a stored quit/part message, and an empty box when there is none", () => {
    leaveReasonHolder.quitPart = "gone fishing";
    wrap(true);
    openSub("general-settings-entry");

    expect((screen.getByTestId("quit-part-reason-input") as HTMLInputElement).value).toBe(
      "gone fishing",
    );
    // The sibling has nothing stored, so it must read empty rather than
    // borrowing its neighbour's text — they are two keys, not one.
    expect((screen.getByTestId("auto-away-reason-input") as HTMLInputElement).value).toBe("");
  });

  it("sends what was typed in the quit/part box when the field loses focus", async () => {
    wrap(true);
    openSub("general-settings-entry");

    const input = screen.getByTestId("quit-part-reason-input");
    fireEvent.input(input, { target: { value: "see you" } });
    fireEvent.blur(input);

    await waitFor(() => {
      expect(leaveReasonHolder.savedQuitPart).toBe("see you");
    });
  });

  it("emptying the box SENDS the empty string — that is the clear gesture", async () => {
    leaveReasonHolder.quitPart = "gone fishing";
    wrap(true);
    openSub("general-settings-entry");

    const input = screen.getByTestId("quit-part-reason-input");
    fireEvent.input(input, { target: { value: "" } });
    fireEvent.blur(input);

    // `toBe("")`, NOT a loose falsy check: `undefined` here would mean the
    // save was never called at all, which is the bug this test exists for —
    // and since issue 2181 it is also the bug the unchanged-field guard could
    // introduce, if it ever decided an emptied box was "nothing to send".
    await waitFor(() => {
      expect(leaveReasonHolder.savedQuitPart).toBe("");
    });
  });

  it("after saving, the input reads through to what the server echoed back", async () => {
    leaveReasonHolder.quitPart = "old";
    wrap(true);
    openSub("general-settings-entry");

    const input = screen.getByTestId("quit-part-reason-input");
    fireEvent.input(input, { target: { value: "" } });
    fireEvent.blur(input);

    // The mock mirrors the server: `""` in, "nothing stored" out. The box
    // must follow THAT, not the string it posted.
    await waitFor(() => {
      expect((screen.getByTestId("quit-part-reason-input") as HTMLInputElement).value).toBe("");
    });
  });

  it("sends what was typed in the auto-away reason box when the field loses focus", async () => {
    wrap(true);
    openSub("general-settings-entry");

    const input = screen.getByTestId("auto-away-reason-input");
    fireEvent.input(input, { target: { value: "sono a pranzo" } });
    fireEvent.blur(input);

    await waitFor(() => {
      expect(leaveReasonHolder.savedAutoAway).toBe("sono a pranzo");
      // Disjoint keys: writing one must not post the other.
      expect(leaveReasonHolder.savedQuitPart).toBeUndefined();
    });
  });

  it("surfaces the server's refusal instead of pretending it saved", async () => {
    leaveReasonHolder.rejectQuitPart = "must not contain CR, LF or NUL";
    wrap(true);
    openSub("general-settings-entry");

    // The error row is the ONLY feedback a failed commit has left now that
    // the button is gone (issue 2181), which is why it outlived the button.
    const input = screen.getByTestId("quit-part-reason-input");
    fireEvent.input(input, { target: { value: "bye\r\nJOIN #evil" } });
    fireEvent.blur(input);

    await waitFor(() => {
      expect(screen.getByTestId("quit-part-reason-error")).toHaveTextContent(/CR, LF or NUL/);
    });
  });

  // The auto-away REASON belongs to the auto-away control, not to a card of
  // its own: it is meaningless without the delay, and "never" makes it
  // inert. Pinning the DOM relationship keeps a later tidy-up from floating
  // it away from the thing that gives it meaning.
  it("keeps the auto-away reason inside the auto-away fieldset", () => {
    wrap(true);
    openSub("general-settings-entry");

    const fieldset = screen.getByTestId("auto-away-reason-input").closest("fieldset");
    expect(fieldset?.querySelector("legend")?.textContent).toMatch(/auto-away/i);
    expect(fieldset?.querySelector('[data-testid="auto-away-select"]')).not.toBeNull();
  });

  // ...whereas the leave message answers a different question and gets its
  // own group. Same rule, opposite direction — and this is the assertion
  // that fails if someone merges the two.
  it("keeps the leave message OUT of the auto-away fieldset", () => {
    wrap(true);
    openSub("general-settings-entry");

    const fieldset = screen.getByTestId("quit-part-reason-input").closest("fieldset");
    expect(fieldset?.querySelector("legend")?.textContent).toMatch(/leave message/i);
    expect(fieldset?.querySelector('[data-testid="auto-away-select"]')).toBeNull();
  });

  // #1766's lesson, applied ahead of time: a text input whose wrapping
  // <label> carries no visible text has no accessible name at all.
  it("leaves both inputs an accessible name", () => {
    wrap(true);
    openSub("general-settings-entry");

    expect(screen.getByLabelText(/quit and part message/i)).toBe(
      screen.getByTestId("quit-part-reason-input"),
    );
    expect(screen.getByLabelText(/reason:/i)).toBe(screen.getByTestId("auto-away-reason-input"));
  });

  // The account-scoped half of the page is where vjt put this: NOT inside
  // `.settings-network-scope`, because one string covers every network.
  it("sits in the account-scoped half, not the per-network block", () => {
    wrap(true);
    openSub("general-settings-entry");

    const scope = screen.queryByTestId("settings-network-scope");
    expect(scope?.contains(screen.getByTestId("quit-part-reason-input")) ?? false).toBe(false);
    expect(scope?.contains(screen.getByTestId("auto-away-reason-input")) ?? false).toBe(false);
  });

  // issue 2181 — Enter is the KEYBOARD commit, and the point of it is that it
  // commits WITHOUT leaving the field: a user who tabs away gets the blur
  // commit anyway, so an Enter that only blurred would be the same gesture
  // spelled twice. Focus is asserted, not assumed.
  it("commits the quit/part box on Enter and leaves the caret where it was", async () => {
    wrap(true);
    openSub("general-settings-entry");

    const input = screen.getByTestId("quit-part-reason-input") as HTMLInputElement;
    input.focus();
    fireEvent.input(input, { target: { value: "ci vediamo" } });
    fireEvent.keyDown(input, { key: "Enter" });

    await waitFor(() => {
      expect(leaveReasonHolder.savedQuitPart).toBe("ci vediamo");
    });
    expect(document.activeElement).toBe(input);
  });

  it("commits the auto-away reason box on Enter", async () => {
    wrap(true);
    openSub("general-settings-entry");

    const input = screen.getByTestId("auto-away-reason-input") as HTMLInputElement;
    input.focus();
    fireEvent.input(input, { target: { value: "torno subito" } });
    fireEvent.keyDown(input, { key: "Enter" });

    await waitFor(() => {
      expect(leaveReasonHolder.savedAutoAway).toBe("torno subito");
      expect(leaveReasonHolder.savedQuitPart).toBeUndefined();
    });
  });

  // issue 2181, the guard that makes the blur trigger affordable. Opening the
  // drawer and closing it again walks focus through both fields; if a blur
  // posted unconditionally, merely LOOKING at the settings would write to the
  // server twice per visit.
  it("does not POST when a field is blurred without being typed in", async () => {
    leaveReasonHolder.quitPart = "gone fishing";
    leaveReasonHolder.autoAway = "sono a pranzo";
    wrap(true);
    openSub("general-settings-entry");

    fireEvent.blur(screen.getByTestId("quit-part-reason-input"));
    fireEvent.blur(screen.getByTestId("auto-away-reason-input"));

    // A save is a promise, so an assertion taken on the spot would pass
    // before it could have run. Give the microtask queue a turn first — and
    // take a POSITIVE reading on the same turn, so "nothing was posted"
    // cannot be "nothing has happened yet".
    await waitFor(() => {
      expect((screen.getByTestId("quit-part-reason-input") as HTMLInputElement).value).toBe(
        "gone fishing",
      );
    });
    expect(leaveReasonHolder.savedQuitPart).toBeUndefined();
    expect(leaveReasonHolder.savedAutoAway).toBeUndefined();
  });

  // The other half of "unchanged": the field WAS touched, and the text ended
  // up where it started. A draft-is-not-null test would call this dirty and
  // post a string the server already holds.
  it("does not POST when the text is typed back to what is stored", async () => {
    leaveReasonHolder.quitPart = "gone fishing";
    wrap(true);
    openSub("general-settings-entry");

    const input = screen.getByTestId("quit-part-reason-input");
    fireEvent.input(input, { target: { value: "gone fishin" } });
    fireEvent.input(input, { target: { value: "gone fishing" } });
    fireEvent.blur(input);

    await waitFor(() => {
      expect((input as HTMLInputElement).value).toBe("gone fishing");
    });
    expect(leaveReasonHolder.savedQuitPart).toBeUndefined();
  });

  // issue 2181's removal, pinned in both directions. The third `save` button
  // in this area — the auto-away CUSTOM MINUTES one — is a different control
  // and was explicitly out of the ruling, so it is the negative control: a
  // sweep that took all three would turn this red.
  it("drops the two reason save buttons and keeps the custom-minutes one", () => {
    wrap(true);
    openSub("general-settings-entry");

    expect(screen.queryByTestId("quit-part-reason-save")).toBeNull();
    expect(screen.queryByTestId("auto-away-reason-save")).toBeNull();

    fireEvent.change(screen.getByTestId("auto-away-select"), { target: { value: "custom" } });
    expect(screen.getByTestId("auto-away-custom-save")).toBeInTheDocument();
  });

  // issue 2181 (scope addendum) — "reason:" used to be a bare text node in a
  // flex row, which is an ANONYMOUS flex item: real in the layout, reachable
  // by no selector. Wrapping it is what gives the label an identity of its
  // own, and it has to come BEFORE the input for the stack to read
  // label-then-field. The <span> stays INSIDE the <label>, so the implicit
  // association — and `getByLabelText(/reason:/i)` above — is untouched.
  it("wraps the auto-away label in a real element ahead of its input", () => {
    wrap(true);
    openSub("general-settings-entry");

    const input = screen.getByTestId("auto-away-reason-input");
    const row = input.closest(".leave-reason-row");
    expect(row).not.toBeNull();

    const label = row?.querySelector(".leave-reason-label");
    expect(label?.textContent).toMatch(/reason:/i);
    // `DOCUMENT_POSITION_FOLLOWING` = the input comes after the label.
    expect((label?.compareDocumentPosition(input) ?? 0) & Node.DOCUMENT_POSITION_FOLLOWING).toBe(
      Node.DOCUMENT_POSITION_FOLLOWING,
    );
  });

  // The stacking itself is a source-level invariant over the stylesheet:
  // jsdom loads no CSS, so nothing in this file can observe the computed
  // layout. On the CLASS and not the instance, which is the whole point —
  // the leave-message row carries no visible text, so the column is inert
  // there and the two rows keep answering identically.
  //
  // 🔴 issue 2209 — READ WHAT THIS TEST CAN AND CANNOT SAY. It asserted
  // `align-items: stretch` and stayed green for the two months the rows
  // rendered centred, because a DECLARATION in the source and an APPLIED
  // value are different facts and jsdom can only show the first. The
  // selector pinned below is the cure's shape, not proof that it wins; the
  // cascade itself is measured in a real engine by
  // `e2e/tests/issue2209-leave-reason-row-stretch.spec.ts`, which is the
  // only artefact here that can go red on a specificity loss.
  it("stacks the leave-reason rows on the class, not on one instance", () => {
    const body = ruleBody(".settings-drawer label.leave-reason-row");

    expect(body).toMatch(/flex-direction:\s*column/);
    expect(body).toMatch(/align-items:\s*stretch/);

    // ...and it is the sheet's ONLY answer for these rows: no
    // `.leave-reason-fieldset .leave-reason-row`, no `@media` re-statement,
    // nothing keyed to one of the two. Read off the parsed selector lists
    // rather than a regex over the raw text, because a rule sitting inside an
    // at-rule block is exactly the kind a text scan reads as absent.
    //
    // issue 2209 — the EXACT string, not a substring: reverting to the bare
    // `.leave-reason-row` reinstates the specificity loss, and `includes`
    // would go green on it.
    const mentioning = allRules()
      .flatMap((rule) => selectorList(rule.selectors))
      .filter((one) => one.includes(".leave-reason-row"));
    expect(mentioning).toEqual([".settings-drawer label.leave-reason-row"]);
  });
});

// issue 1993 — the general sub-page rework. Three axes, all of them about
// what the page SAYS about itself: the network-scoped block is grouped under
// the selector that governs it (1); identity and the NickServ password apply
// as ONE gesture (2); the write-once profile fields left for a sub-page (3).
// The copy pass (6) is guarded as a shape rule, not as a string pin.
describe("SettingsDrawer (issue 1993 — general sub-page rework)", () => {
  const userMe = {
    kind: "user" as const,
    id: "u1",
    name: "alice",
    is_admin: false,
    inserted_at: "2026-06-29T00:00:00Z",
  };

  const netRow = (id: number, slug: string, nick: string) => ({
    kind: "user" as const,
    id,
    slug,
    nick,
    ident: "grp" as string | null,
    realname: "Real Name" as string | null,
    connection_state: "connected" as const,
    connection_state_reason: null as string | null,
    connection_state_changed_at: null as string | null,
    inserted_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
  });

  const seedUser = (rows: ReturnType<typeof netRow>[]) => {
    meHolder.current = userMe;
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    networksHolder.current = rows;
  };

  const openGeneral = () => {
    wrap(true);
    openSub("general-settings-entry");
  };

  // ── (1) the selector governs a VISIBLE group ──────────────────────────
  it("lifts the network selector out of the identity card, above the group it governs", () => {
    seedUser([netRow(1, "azzurra", "nick-a"), netRow(2, "libera", "nick-b")]);
    openGeneral();

    const group = screen.getByTestId("settings-network-scope");
    const select = screen.getByTestId("settings-identity-network-select");
    const identity = screen.getByTestId("settings-section-identity");

    // The selector is IN the group and NO LONGER inside the identity card —
    // the burial this issue reports.
    expect(group.contains(select)).toBe(true);
    expect(identity.contains(select)).toBe(false);
    // …and it precedes the card whose scope it decides.
    expect(
      select.compareDocumentPosition(identity) & Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy();
    expect(group.contains(identity)).toBe(true);
  });

  it("keeps the one-option picker hidden (#497) and still groups the card", () => {
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    // #497's ruling survives the regroup: a single network renders no picker.
    expect(screen.queryByTestId("settings-identity-network-select")).toBeNull();
    const group = screen.getByTestId("settings-network-scope");
    expect(group.contains(screen.getByTestId("settings-section-identity"))).toBe(true);
  });

  it("leaves the account-scoped knobs OUTSIDE the network-scoped group", () => {
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    const group = screen.getByTestId("settings-network-scope");
    expect(group.contains(screen.getByTestId("upload-ttl-select"))).toBe(false);
    expect(group.contains(screen.getByTestId("auto-away-select"))).toBe(false);
    // issue 2157 — the video switch is DEVICE-scoped, which is neither of the
    // two scopes this group sorts by, so it belongs on the same side of the
    // line as the account knobs: outside.
    expect(group.contains(screen.getByTestId("video-processing-toggle"))).toBe(false);
  });

  // ── (2) one apply for identity + NickServ password ────────────────────
  it("moves the password into the identity card under its real name, with no save button of its own", () => {
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    const identity = screen.getByTestId("settings-section-identity");
    const pw = screen.getByTestId("settings-network-password-input");
    expect(identity.contains(pw)).toBe(true);
    // "Network password" was the wrong name for a NickServ secret.
    expect(screen.getByLabelText(/nickserv password/i)).toBe(pw);
    // The rival apply is gone — one button, one confirm.
    expect(screen.queryByTestId("settings-password-apply")).toBeNull();
    expect(screen.queryByTestId("settings-section-password")).toBeNull();
  });

  it("applies identity AND password from the single apply", async () => {
    const api = await import("../lib/api");
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    fireEvent.input(screen.getByLabelText(/^nick$/i), { target: { value: "nick-a2" } });
    const pw = screen.getByTestId("settings-network-password-input") as HTMLInputElement;
    fireEvent.input(pw, { target: { value: "s3cret" } });

    const applyBtn = screen.getByTestId("settings-identity-apply");
    fireEvent.click(applyBtn); // arm
    fireEvent.click(applyBtn); // confirm

    await waitFor(() => {
      expect(api.putNetworkPassword).toHaveBeenCalledWith("test-bearer", "azzurra", "s3cret");
    });
    await waitFor(() => {
      expect(api.updateNetworkIdentity).toHaveBeenCalledWith("test-bearer", "azzurra", {
        nick: "nick-a2",
        ident: "grp",
        realname: "Real Name",
      });
    });
    // The field clears on a stored secret — the only readback a write-only
    // value can offer.
    await waitFor(() => expect(pw.value).toBe(""));
  });

  it("never sends a blank password (leave-blank-to-keep survives the merge)", async () => {
    const api = await import("../lib/api");
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    fireEvent.input(screen.getByLabelText(/^nick$/i), { target: { value: "nick-a2" } });
    const applyBtn = screen.getByTestId("settings-identity-apply");
    fireEvent.click(applyBtn);
    fireEvent.click(applyBtn);

    await waitFor(() => expect(api.updateNetworkIdentity).toHaveBeenCalledTimes(1));
    expect(api.putNetworkPassword).not.toHaveBeenCalled();
  });

  it("does not re-apply an untouched identity just because a password was typed", async () => {
    const api = await import("../lib/api");
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    fireEvent.input(screen.getByTestId("settings-network-password-input"), {
      target: { value: "s3cret" },
    });
    const applyBtn = screen.getByTestId("settings-identity-apply");
    fireEvent.click(applyBtn);
    fireEvent.click(applyBtn);

    await waitFor(() => expect(api.putNetworkPassword).toHaveBeenCalledTimes(1));
    // One reconnect, not two: the identity door is not knocked on for a
    // value that did not change.
    expect(api.updateNetworkIdentity).not.toHaveBeenCalled();
  });

  it("a refused password aborts the apply before the identity reconnect", async () => {
    const api = await import("../lib/api");
    vi.mocked(api.putNetworkPassword).mockRejectedValueOnce(new Error("too short"));
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    fireEvent.input(screen.getByLabelText(/^nick$/i), { target: { value: "nick-a2" } });
    fireEvent.input(screen.getByTestId("settings-network-password-input"), {
      target: { value: "x" },
    });
    const applyBtn = screen.getByTestId("settings-identity-apply");
    fireEvent.click(applyBtn);
    fireEvent.click(applyBtn);

    await waitFor(() => expect(screen.getByTestId("settings-password-error")).toBeInTheDocument());
    // Fail fast: bouncing the session for the half of the gesture that DID
    // work would leave the operator guessing which half landed.
    expect(api.updateNetworkIdentity).not.toHaveBeenCalled();
  });

  it("says nothing was applied instead of bouncing an unchanged card", async () => {
    const api = await import("../lib/api");
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    const applyBtn = screen.getByTestId("settings-identity-apply");
    fireEvent.click(applyBtn);
    fireEvent.click(applyBtn);

    await waitFor(() =>
      expect(screen.getByTestId("settings-identity-ok")).toHaveTextContent(/no changes/i),
    );
    expect(api.updateNetworkIdentity).not.toHaveBeenCalled();
    expect(api.putNetworkPassword).not.toHaveBeenCalled();
  });

  // ── (3) profile / avatar / peer-profiles behind a sub-page ────────────
  it("moves profile, avatar and the peer-profiles opt-in off the general page", () => {
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    expect(screen.queryByTestId("settings-section-profile")).toBeNull();
    expect(screen.queryByTestId("settings-section-avatar")).toBeNull();
    expect(screen.queryByTestId("show-peer-profiles-toggle")).toBeNull();
    expect(screen.getByTestId("profile-settings-entry")).toBeInTheDocument();
  });

  it("the profile row opens the sub-page; back returns to general, not to the index", () => {
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();

    fireEvent.click(screen.getByTestId("profile-settings-entry"));
    expect(screen.getByTestId("profile-subpage")).toBeInTheDocument();
    expect(screen.getByTestId("settings-section-profile")).toBeInTheDocument();
    expect(screen.getByTestId("settings-section-avatar")).toBeInTheDocument();
    expect(screen.getByTestId("show-peer-profiles-toggle")).toBeInTheDocument();
    // The general page is replaced while the sub-page is up.
    expect(screen.queryByTestId("settings-section-identity")).toBeNull();

    fireEvent.click(screen.getByTestId("profile-back"));
    expect(screen.getByTestId("general-subpage")).toBeInTheDocument();
    expect(screen.queryByTestId("profile-subpage")).toBeNull();
    // …and NOT the index: the row that opened it lives one level in.
    expect(screen.queryByTestId("themes-settings-entry")).toBeNull();
  });

  it("the sub-page carries the same network scope its cards are keyed to", () => {
    seedUser([netRow(1, "azzurra", "nick-a"), netRow(2, "libera", "nick-b")]);
    openGeneral();
    fireEvent.click(screen.getByTestId("profile-settings-entry"));

    const group = screen.getByTestId("settings-network-scope");
    const select = screen.getByTestId("settings-identity-network-select");
    expect(group.contains(select)).toBe(true);
    expect(group.contains(screen.getByTestId("settings-section-profile"))).toBe(true);
    expect(group.contains(screen.getByTestId("settings-section-avatar"))).toBe(true);
    // The opt-in is ACCOUNT-scoped (issue 1993 point 4 is NOT in this slice),
    // so it must not sit inside a group that claims a network.
    expect(group.contains(screen.getByTestId("show-peer-profiles-toggle"))).toBe(false);
  });

  it("keeps the account-scoped opt-in reachable with no networks at all", () => {
    meHolder.current = userMe;
    subjectHolder.current = { kind: "user", id: "u1", name: "alice" };
    networksHolder.current = [];
    openGeneral();

    fireEvent.click(screen.getByTestId("profile-settings-entry"));
    expect(screen.getByTestId("show-peer-profiles-toggle")).toBeInTheDocument();
    // Nothing network-scoped to show, so no group claiming one.
    expect(screen.queryByTestId("settings-network-scope")).toBeNull();
  });

  // ── (6) the blurbs ────────────────────────────────────────────────────
  // A length pin would rot on the first reword; what the issue asks for is a
  // SHAPE — one sentence per control. Counting terminators is the objective
  // form of "one short line", and it fails the 2-3 sentence paragraphs the
  // issue measured without freezing a single word of the replacement.
  it.each([
    ["general", "general-subpage", "general-settings-entry"],
    ["profile", "profile-subpage", "profile-settings-entry"],
  ])("every %s blurb is one sentence", (_name, pageTestId, entryTestId) => {
    seedUser([netRow(1, "azzurra", "nick-a")]);
    openGeneral();
    if (entryTestId === "profile-settings-entry") {
      fireEvent.click(screen.getByTestId(entryTestId));
    }
    const page = screen.getByTestId(pageTestId);
    const blurbs = Array.from(
      page.querySelectorAll(".settings-section-blurb, .settings-identity-hint"),
    );
    expect(blurbs.length).toBeGreaterThan(0);
    for (const blurb of blurbs) {
      const text = (blurb.textContent ?? "").trim();
      expect(text.length).toBeGreaterThan(0);
      const sentences = (text.match(/\./g) ?? []).length;
      expect(sentences, `too many sentences in: ${text}`).toBeLessThanOrEqual(1);
    }
  });
});

// issue 2164 — the text-size control after the ruling: six preset rungs (XS
// joins at 11px) that WRITE THEIR NUMBER, plus an advanced numeric field
// clamped 9–28px. The presets stay radios and keep their `font-size-<KEY>`
// testids verbatim — four e2e specs address them, two by tapping and two by
// seeding the old localStorage KEY, and the migration is what keeps the
// second pair working.
describe("SettingsDrawer text size — presets write numbers, custom clamps (issue 2164)", () => {
  const STORAGE_KEY = "cicchetto.fontSize";
  const customBox = () => screen.getByTestId("font-size-custom-input") as HTMLInputElement;

  const openDisplay = () => {
    wrap(true);
    openSub("display-settings-entry");
  };

  beforeEach(() => localStorage.removeItem(STORAGE_KEY));

  it("renders one radio per rung, in ladder order, valued at its px", async () => {
    const { FONT_SIZE_PRESETS } = await import("../lib/fontSize");
    openDisplay();

    const fieldset = screen.getByTestId("font-size-XS").closest("fieldset");
    const radios = Array.from(
      fieldset?.querySelectorAll<HTMLInputElement>('input[type="radio"]') ?? [],
    );

    expect(radios.map((r) => [r.dataset.testid, r.value])).toEqual(
      FONT_SIZE_PRESETS.map((p) => [`font-size-${p.key}`, String(p.px)]),
    );
  });

  it("checks the rung whose px is in effect", () => {
    localStorage.setItem(STORAGE_KEY, "12");
    openDisplay();
    expect((screen.getByTestId("font-size-S") as HTMLInputElement).checked).toBe(true);
    expect((screen.getByTestId("font-size-M") as HTMLInputElement).checked).toBe(false);
  });

  it("checks no rung at all while a custom size is in effect", async () => {
    const { FONT_SIZE_PRESETS } = await import("../lib/fontSize");
    localStorage.setItem(STORAGE_KEY, "13");
    openDisplay();
    for (const preset of FONT_SIZE_PRESETS) {
      expect(
        (screen.getByTestId(`font-size-${preset.key}`) as HTMLInputElement).checked,
        `${preset.key} must not be checked at 13px`,
      ).toBe(false);
    }
  });

  it("writes the rung's NUMBER through the module, not its key", async () => {
    const fontSize = await import("../lib/fontSize");
    openDisplay();
    fireEvent.click(screen.getByTestId("font-size-XS"));
    expect(fontSize.setFontSizePx).toHaveBeenCalledWith(11);
    expect(localStorage.getItem(STORAGE_KEY)).toBe("11");
  });

  it("offers the advanced field inside the same fieldset, bounded by the ruled clamp", async () => {
    const { FONT_SIZE_MIN_PX, FONT_SIZE_MAX_PX } = await import("../lib/fontSize");
    openDisplay();

    const box = customBox();
    expect(box.type).toBe("number");
    expect(box.min).toBe(String(FONT_SIZE_MIN_PX));
    expect(box.max).toBe(String(FONT_SIZE_MAX_PX));
    expect(box.closest("fieldset")).toBe(screen.getByTestId("font-size-XS").closest("fieldset"));
  });

  it("takes an in-range number the presets do not offer", async () => {
    const fontSize = await import("../lib/fontSize");
    openDisplay();
    fireEvent.change(customBox(), { target: { value: "13" } });
    expect(fontSize.setFontSizePx).toHaveBeenCalledWith(13);
    expect(localStorage.getItem(STORAGE_KEY)).toBe("13");
  });

  it("clamps an out-of-range entry instead of refusing it", () => {
    openDisplay();
    fireEvent.change(customBox(), { target: { value: "400" } });
    expect(localStorage.getItem(STORAGE_KEY)).toBe("28");
    expect(customBox().value).toBe("28");
  });

  // The half a reactive `value=` cannot carry on its own: when the typed
  // number clamps ONTO the size already in effect the signal never changes,
  // so nothing re-renders and the box would keep displaying the number that
  // did not take. The handler writes the applied value back to the element.
  it("snaps the box back even when the clamp lands on the size already in effect", () => {
    localStorage.setItem(STORAGE_KEY, "28");
    openDisplay();
    fireEvent.change(customBox(), { target: { value: "50" } });
    expect(localStorage.getItem(STORAGE_KEY)).toBe("28");
    expect(customBox().value).toBe("28");
  });

  // Same reason `onAutoAwayCustomSave` refuses a blank: `Number("")` is 0,
  // which would clamp onto the 9px floor and shrink the whole app because
  // somebody cleared the box to retype. An emptied box is not an instruction.
  it("treats an emptied box as no instruction and restores what is in effect", async () => {
    const fontSize = await import("../lib/fontSize");
    localStorage.setItem(STORAGE_KEY, "22");
    openDisplay();
    fireEvent.change(customBox(), { target: { value: "" } });
    expect(fontSize.setFontSizePx).not.toHaveBeenCalled();
    expect(localStorage.getItem(STORAGE_KEY)).toBe("22");
    expect(customBox().value).toBe("22");
  });
});

// issue 2347 — the default ban type `/kb` and the Kickban menu entry use. The
// select reads the `banMaskPref` cache and writes through `putBanMaskForm`;
// the cache is real here and only the REST pair is stubbed, so these cases
// pin the drawer wiring end to end on the client.
describe("SettingsDrawer — ban type (issue 2347)", () => {
  beforeEach(async () => {
    const pref = await import("../lib/banMaskPref");
    pref.resetBanMaskFormForTests();
  });

  const select = () => screen.getByTestId("ban-mask-form-select") as HTMLSelectElement;

  it("hydrates from the server when the drawer opens, and shows the stored type", async () => {
    const api = await import("../lib/userSettings");
    vi.mocked(api.getBanMaskForm).mockResolvedValueOnce("user_host");
    wrap(true);
    openSub("general-settings-entry");

    await waitFor(() => {
      expect(api.getBanMaskForm).toHaveBeenCalledWith("test-bearer");
      expect(select().value).toBe("user_host");
    });
  });

  it("offers exactly the three forms, under a legend of its own", () => {
    wrap(true);
    openSub("general-settings-entry");

    expect(Array.from(select().options).map((o) => o.value)).toEqual(["host", "nick", "user_host"]);
    expect(select().closest("fieldset")?.querySelector("legend")?.textContent).toMatch(/ban type/i);
  });

  it("choosing a type saves it and the select follows the server's echo", async () => {
    const api = await import("../lib/userSettings");
    wrap(true);
    openSub("general-settings-entry");

    fireEvent.change(select(), { target: { value: "nick" } });

    await waitFor(() => {
      expect(api.putBanMaskForm).toHaveBeenCalledWith("test-bearer", "nick");
      expect(select().value).toBe("nick");
    });
  });

  it("a refused save names the error and leaves the stored type in place", async () => {
    const api = await import("../lib/userSettings");
    vi.mocked(api.putBanMaskForm).mockRejectedValueOnce(new ApiError(422, "validation_failed"));
    wrap(true);
    openSub("general-settings-entry");

    fireEvent.change(select(), { target: { value: "nick" } });

    await waitFor(() => {
      expect(screen.getByTestId("ban-mask-form-error")).toHaveTextContent(
        t("apiError.validationFailedThe"),
      );
    });
    expect(select().value).toBe("host");
  });
});
