import { fireEvent, render, screen, waitFor } from "@solidjs/testing-library";
import { batch, createSignal } from "solid-js";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ApiError, type MeResponse } from "../lib/api";
import { activeAudio, closeAudio, playAudio } from "../lib/audioPlayer";
import { channelKey } from "../lib/channelKey";
import { setDraft } from "../lib/compose";
import { acceptConfirm, confirmRequest, dismissConfirm } from "../lib/confirmDialog";
import type { Chat, ChatRow, IdentityCheck } from "../lib/e2e/chatStore";
import type { PeerTrust } from "../lib/e2e/client";
import type { ElsewhereReason } from "../lib/e2e/identity";
import type { SasView } from "../lib/e2e/sas";
import { SAS_EMOJI } from "../lib/e2e/sasEmoji";
import { base64Unpadded } from "../lib/e2e/wire";
import type { Arriving } from "../lib/encryptedArriving";
import { friendlyApiError } from "../lib/friendlyApiError";
import { closeMediaViewer, mediaViewerState, openMediaViewer } from "../lib/mediaViewer";
import {
  overlayCount,
  overlayEscapeDepth,
  popOverlay,
  pushOverlay,
  runTopmostOverlayEscape,
} from "../lib/overlayScrollLock";
import { wireBody } from "../lib/sendPipeline";
import { pressAndClick } from "./helpers/pointerEvents";
import { ruleBody, themeCss } from "./helpers/themeCss";

// issue 2430 — the encrypted query window: the pane, and since issue 2485 its
// technical half in the right rail (EncryptedRail), rendered side by side as
// Shell mounts them. The chat glue (lib/encryptedChats) is the boundary: its
// reads are signals here and its verbs are spies, so these tests pin what the
// window shows where, and which verb each control reaches. `trustOf`,
// `openAlarm` and `unreadableStep` stay the real ones: the badge and the step are their answers,
// not copies of them.
// A key is a master.

const KEY = "J2bCqN5ukKUq1qDNgzWbn9GZ7xjzM2bA0f9yqkvq0Ss";
const OWN = "7hPz0kdkCq0cH1L2oW9i3l0gq3uM8V8vxa5w8Kq2yYk";

// issue 2544 — this identity's devices as `ownDevicesHere` answers them:
// this browser's, then a phone paired to it, and one a server before
// protocol 57 listed without a date.
const DEVICES = [
  {
    did: "8oQnELjX3ZU",
    ed25519: "74fc4YABO7QlCkzBkjhbhdhM4xdZRNIi99r8JCw40vg",
    addedAt: "2026-11-01T10:00:00Z",
    here: true,
  },
  {
    did: "AaZaARRDyBk",
    ed25519: "C1pM3r0jxW8Rf9yq0sJx4pSgq0dKkq9iYwXv2Lh7aNQ",
    addedAt: "2026-11-03T18:30:00Z",
    here: false,
  },
  {
    did: "AbZbARRDyBk",
    ed25519: "dU7mV2kq3Fq0xRrJ8p1Kc5bN9sWg4hT6yZaE0iLoMvA",
    addedAt: null,
    here: false,
  },
];

const [chat, setChat] = createSignal<Chat | undefined>(undefined);
const [rows, setRows] = createSignal<ChatRow[] | undefined>(undefined);
const [trust, setTrust] = createSignal<PeerTrust | null>(null);
// Never equal to itself, as `ownKey` is not: encryptedChats writes the whole
// record again on every refresh, so a refresh that keeps the key still wakes
// whatever reads it.
const [own, setOwn] = createSignal<string | undefined>(undefined, { equals: false });
const [visible, setVisible] = createSignal(true);
const [sas, setSas] = createSignal<SasView | null>(null);
// issue 2547 — why the network's identity is elsewhere, or null while it is
// not: `identityElsewhere` is derived from it, as encryptedChats derives it.
const [elsewhere, setElsewhere] = createSignal<ElsewhereReason | null>(null);
// issue 2513 — the one chat (`slug/nick`) the sidebar's toggle shows as its
// ciphertext, or none.
const [wireView, setWireView] = createSignal<string | null>(null);

const loadEncryptedChat = vi.hoisted(() => vi.fn());
const readEncryptedChat = vi.hoisted(() => vi.fn());
const sendEncrypted = vi.hoisted(() => vi.fn());
const pinEncryptedKey = vi.hoisted(() => vi.fn());
const verifyEncrypted = vi.hoisted(() => vi.fn());
const deleteEncryptedChat = vi.hoisted(() => vi.fn());
const replaceEncryptedIdentity = vi.hoisted(() => vi.fn());
const identityDevices = vi.hoisted(() => vi.fn());
const rekeyEncrypted = vi.hoisted(() => vi.fn());
const copyText = vi.hoisted(() => vi.fn());
const holdsMasterHere = vi.hoisted(() => vi.fn());
const ownDevicesHere = vi.hoisted(() => vi.fn());
const revokeDeviceHere = vi.hoisted(() => vi.fn());
const openQueryWindowState = vi.hoisted(() => vi.fn());
const sendCtcpQuery = vi.hoisted(() => vi.fn(async () => undefined));
const loadMore = vi.hoisted(() => vi.fn(async () => undefined));
const loadNewer = vi.hoisted(() => vi.fn(async () => undefined));
const refreshScrollback = vi.hoisted(() => vi.fn(async () => undefined));
const openEncryptedFile = vi.hoisted(() => vi.fn());
// Who is signed in, as `networks.user()` answers it. Hoisted: the networks
// mock is read while modules load, before a module-level signal exists.
const signedIn = vi.hoisted(() => ({ me: null as MeResponse | null }));
const setMe = (me: MeResponse | null): void => {
  signedIn.me = me;
};

const panel = vi.hoisted(() => ({
  onClose: null as null | (() => void),
  mounted: 0,
  unmounted: 0,
}));

vi.mock("../lib/encryptedChats", async (importOriginal) => ({
  trustOf: (await importOriginal<typeof import("../lib/encryptedChats")>()).trustOf,
  openAlarm: (await importOriginal<typeof import("../lib/encryptedChats")>()).openAlarm,
  unreadableStep: (await importOriginal<typeof import("../lib/encryptedChats")>()).unreadableStep,
  encryptedChat: () => chat(),
  encryptedRows: () => rows(),
  encryptedTrust: () => trust(),
  encryptedSas: () => sas(),
  ownKey: () => own(),
  identityElsewhere: () => elsewhere() !== null,
  elsewhereReason: () => elsewhere(),
  identityDevices,
  // issue 2513 — the sidebar's toggle (its own tests drive it): the pane reads
  // it for its own chat, never another's.
  encryptedWireView: (slug: string, nick: string) => wireView() === `${slug}/${nick}`,
  replaceEncryptedIdentity,
  loadEncryptedChat,
  readEncryptedChat,
  sendEncrypted,
  pinEncryptedKey,
  verifyEncrypted,
  deleteEncryptedChat,
  rekeyEncrypted,
  pairedHere: vi.fn(),
  // What the scrollback pane and the compose store follow (issue 2512); the
  // tests that read them drive them through encryptedChats' own suite.
  encryptedSendSubmitted: () => null,
  lastEncryptedSend: () => null,
  encryptedChatDeleted: () => null,
}));
// issue 2577 — the peer's messages on their way, as lib/encryptedArriving
// answers them per chat (its own suite drives the store): keyed `slug/nick`.
const [arrivals, setArrivals] = createSignal<Record<string, Arriving[]>>({});
vi.mock("../lib/encryptedArriving", () => ({
  encryptedArriving: (slug: string, nick: string) => arrivals()[`${slug}/${nick}`] ?? [],
}));
// Whether this browser holds the network's master, and the add-a-device
// panel itself (its own tests drive it): the pane decides only what to offer.
vi.mock("../lib/e2e/pairingDeps", () => ({
  holdsMasterHere,
  ownDevicesHere,
  revokeDeviceHere,
  pairingDeps: vi.fn(),
}));
vi.mock("../AddDevicePanel", async () => {
  const { onCleanup } = await import("solid-js");
  return {
    default: (props: { onClose: () => void }) => {
      panel.onClose = props.onClose;
      panel.mounted += 1;
      onCleanup(() => {
        panel.unmounted += 1;
      });
      const el = document.createElement("div");
      el.dataset.testid = "add-device-panel";
      return el;
    },
  };
});
vi.mock("../lib/documentVisibility", () => ({ isDocumentVisible: () => visible() }));
// A nick's click opens its query (issue 2498): the network resolves, and the
// query door is a spy, so a test reads which nick it opened, if any. The
// network is a connected one, as the scrollback pane and the compose box
// (issue 2512) find it in the list.
vi.mock("../lib/networks", async (importOriginal) => {
  const azzurra = {
    kind: "user" as const,
    id: 7,
    slug: "azzurra",
    nick: "alice",
    connection_state: "connected" as const,
    connection_state_reason: null,
    connection_state_changed_at: null,
    inserted_at: "",
    updated_at: "",
  };
  return {
    ...(await importOriginal<typeof import("../lib/networks")>()),
    networks: () => [azzurra],
    // Who is signed in: null (no own nick, so no line is a mention) unless a
    // test signs someone in with `setMe`.
    user: () => signedIn.me,
    networkBySlug: (slug: string) => (slug === "azzurra" ? azzurra : undefined),
    networkIdBySlug: () => 7,
  };
});
vi.mock("../lib/queryWindows", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/queryWindows")>()),
  canonicalQueryNick: (_networkId: number, nick: string) => nick,
  openQueryWindowState,
}));
vi.mock("../lib/clipboard", () => ({ copyText }));
// A nick menu's CTCP verb (issue 2512): a boundary spy, so a test reads which
// window it answers in.
vi.mock("../lib/ctcpQuery", () => ({ sendCtcpQuery }));
// grappa's paging verbs (issue 2512): spies, so a test reads that the window
// pages nothing from grappa's scrollback.
// issue 2517 — the attachment's open is a boundary spy: these tests pin what
// the CARD does with the outcome (who owns the blob URL), not the
// fetch-and-decrypt, which has its own file.
vi.mock("../lib/encryptedFileOpen", () => ({ openEncryptedFile }));
vi.mock("../lib/scrollback", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/scrollback")>()),
  loadMore,
  loadNewer,
  refreshScrollback,
}));

const {
  default: EncryptedChatPane,
  ELSEWHERE_WHY,
  fileCard,
  heldDevicesLine,
  NO_CIPHERTEXT,
  UNSENT,
} = await import("../EncryptedChatPane");
const { default: EncryptedRail } = await import("../EncryptedRail");
const { formatTime } = await import("../ScrollbackPane");
const { formatDateTime } = await import("../lib/dateFormat");

const at = 1_700_000_000_000;

beforeEach(() => {
  vi.clearAllMocks();
  for (const fn of [
    loadEncryptedChat,
    readEncryptedChat,
    sendEncrypted,
    copyText,
    verifyEncrypted,
    deleteEncryptedChat,
    replaceEncryptedIdentity,
    rekeyEncrypted,
  ]) {
    fn.mockResolvedValue(undefined);
  }
  pinEncryptedKey.mockResolvedValue("pinned");
  identityDevices.mockResolvedValue({ listed: 1, lastActive: null });
  holdsMasterHere.mockResolvedValue(true);
  ownDevicesHere.mockResolvedValue(DEVICES);
  revokeDeviceHere.mockResolvedValue("revoked");
  panel.mounted = 0;
  panel.unmounted = 0;
  setChat({ nick: "Bob", open: true, unread: 0 });
  setRows([]);
  setTrust(null);
  setOwn(OWN);
  setVisible(true);
  setSas(null);
  setElsewhere(null);
  setWireView(null);
  setMe(null);
  setArrivals({});
  dismissConfirm();
  // The compose store is the app's one (issue 2512): each test starts on an
  // empty draft for the window.
  setDraft(channelKey("azzurra", "$e2e:bob"), "");
});

const Pane = () => (
  <EncryptedChatPane
    networkSlug="azzurra"
    nick="bob"
    ownNick="alice"
    windowsOpener={null}
    railOpener={null}
    onDialogOpen={null}
  />
);

// The window as Shell mounts it on desktop: the pane, and the rail beside it.
const renderPane = () =>
  render(() => (
    <>
      <Pane />
      <EncryptedRail networkSlug="azzurra" nick="bob" />
    </>
  ));

const within = (testId: string) => screen.getByTestId(testId);

// The chat's messages, as the scrollback's lines (issue 2498): each read as
// its kind and the nick it names, and its body.
const lines = () =>
  Array.from(
    screen.getByTestId("e2e-pane").querySelectorAll<HTMLElement>("[data-testid=scrollback-line]"),
  );
const line = (row: HTMLElement) =>
  `${row.dataset.kind} ${row.querySelector(".scrollback-sender")?.textContent}`;
const body = (row: HTMLElement | undefined) => row?.querySelector(".scrollback-body")?.textContent;

// issue 2512 — the window's compose line is the compose box every window has,
// and the scroll is the scrollback pane's.
const composer = () =>
  within("e2e-pane").querySelector("textarea[data-compose-input]") as HTMLTextAreaElement;
const composeShut = () => (within("e2e-pane").querySelector(".e2e-compose") as HTMLElement).inert;
const type = (text: string) => fireEvent.input(composer(), { target: { value: text } });
const enter = () => fireEvent.keyDown(composer(), { key: "Enter" });

// jsdom lays nothing out: a test stages the geometry it reads on the
// prototype, for the elements `get` answers for, and every other element keeps
// its native (zero) reading. A write to a staged element goes to `set`, or
// nowhere when there is none (a reader holds the position). Returns the undo.
const stage = (
  name: string,
  get: (el: HTMLElement) => number | undefined,
  set: ((el: HTMLElement, value: number) => void) | null,
): (() => void) => {
  const native = Object.getOwnPropertyDescriptor(HTMLElement.prototype, name);
  const inherited = Object.getOwnPropertyDescriptor(Element.prototype, name);
  Object.defineProperty(HTMLElement.prototype, name, {
    configurable: true,
    get(this: HTMLElement) {
      return get(this) ?? (native ?? inherited)?.get?.call(this);
    },
    set(this: HTMLElement, value: number) {
      if (get(this) === undefined) (native ?? inherited)?.set?.call(this, value);
      else set?.(this, value);
    },
  });
  return () => {
    if (native) Object.defineProperty(HTMLElement.prototype, name, native);
    else delete (HTMLElement.prototype as unknown as Record<string, unknown>)[name];
  };
};

const isList = (el: Element) => el.matches("[data-testid=scrollback]");

describe("EncryptedChatPane", () => {
  it("loads the chat it shows, names the peer as the chat spells it, and composes in the compose box", () => {
    renderPane();
    expect(loadEncryptedChat).toHaveBeenCalledWith("azzurra", "bob");
    expect(within("e2e-pane").querySelector(".e2e-heading")?.textContent).toBe("Bob");
    // The compose box names the window as it was opened, as a query's does.
    expect(composer().getAttribute("placeholder")).toBe("encrypted message to bob");
  });

  it("the trust badge: not verified, then verified once pinned, then an alarm after it", () => {
    renderPane();
    // Read again each time: the badge moves into its button once it is the
    // comparison's door (issue 2507), and out of it again.
    const badge = () => screen.getByTestId("e2e-peer-trust");
    expect(badge().dataset.trust).toBe("unverified");
    expect(badge().textContent).toBe("not verified");

    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([{ kind: "pinned", id: "p", at, nick: "Bob", ed25519: KEY }]);
    expect(badge().dataset.trust).toBe("verified");
    expect(screen.getByTestId("e2e-rail-trust").dataset.trust).toBe("verified");

    setRows([
      { kind: "pinned", id: "p", at, nick: "Bob", ed25519: KEY },
      { kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN },
    ]);
    expect(badge().dataset.trust).toBe("alarm");
    expect(badge().textContent).toBe("key changed");
  });

  it("the top bar is verification only: no key, no pin form, no device, no comparison running in it", () => {
    setTrust({ master: KEY, verified: false, devices: 2 });
    setRows([{ kind: "accepted", id: "p", at, nick: "Bob", ed25519: KEY }]);
    renderPane();
    const bar = screen.getByTestId("e2e-pane").querySelector("header") as HTMLElement;

    expect(bar.textContent).not.toContain(KEY);
    expect(bar.textContent).not.toContain(OWN);
    expect(bar.querySelector("input")).toBeNull();
    expect(bar.querySelector("[data-testid=e2e-sas]")).toBeNull();
    // What it does carry: the badge and the chat's two tools.
    expect(bar.querySelector("[data-testid=e2e-peer-trust]")).not.toBeNull();
    expect(bar.querySelector("[data-testid=e2e-search-toggle]")).not.toBeNull();
    expect(bar.querySelector("[data-testid=e2e-delete-chat]")).not.toBeNull();
  });

  // issue 2498 (vjt's ruling): one renderer. The messages are the scrollback's
  // lines, as in any query: the time, `<nick>` with our own nick as the
  // network knows it, the body on the same line. The encryption is the line's
  // decoration (the lock, the delivery state), and a message that cannot be
  // read is the line the scrollback draws for one.
  it("shows the messages as the scrollback's lines, each marked encrypted, and none of the key events the store keeps", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "ciao" },
      { kind: "out", id: "2", at, body: "waiting", state: "queued", reason: null },
      { kind: "out", id: "3", at, body: "done", state: "sent", reason: null },
      { kind: "out", id: "4", at, body: "nope", state: "failed", reason: "rate-limited" },
      { kind: "out", id: "4b", at, body: "early", state: "failed", reason: "no-budget" },
      { kind: "undecryptable", id: "5", at, nick: "Bob" },
      { kind: "key_alarm", id: "6", at, nick: "Bob", presented: OWN },
      { kind: "pinned", id: "7", at, nick: "Bob", ed25519: KEY },
      { kind: "accepted", id: "8", at, nick: "Bob", ed25519: KEY },
      { kind: "sas_asked", id: "9", at, nick: "Bob", by: "you" },
      { kind: "sas_asked", id: "10", at, nick: "Bob", by: "peer" },
      { kind: "sas_cancelled", id: "11", at, nick: "Bob", by: "you", reason: "timeout" },
      { kind: "sas_cancelled", id: "12", at, nick: "Bob", by: "peer", reason: "its own words" },
      { kind: "verified", id: "13", at, nick: "Bob", ed25519: KEY },
    ]);
    renderPane();
    const shown = lines();
    expect(shown.map(line)).toEqual([
      "privmsg <Bob>",
      "privmsg <alice>",
      "privmsg <alice>",
      "privmsg <alice>",
      "privmsg <alice>",
      "server_event Bob",
    ]);
    for (const row of shown) {
      expect(row.querySelector(".scrollback-time")?.textContent).toBe(formatTime(at));
      expect(row.querySelector(".encrypted-marker")).not.toBeNull();
    }
    expect(body(shown[0])).toBe("ciao");
    expect(body(shown[1])).toBe("waiting");
    expect(shown[1]?.textContent).toContain("waiting for keys");
    expect(shown[2]?.querySelector("[data-testid=e2e-row-state]")?.textContent).toBe("");
    expect(shown[3]?.textContent).toContain("not sent: grappa's queue for this peer is full");
    expect(shown[4]?.textContent).toContain(
      "not sent: the network is not connected yet, so it could not be sized",
    );
    expect(shown[5]?.textContent).toContain(
      "Bob sent you 1 encrypted message that cannot be read here",
    );
    // The scrollback pane's own list holds them (issue 2512).
    const list = within("e2e-pane").querySelector("[data-testid=scrollback]") as HTMLElement;
    expect(shown.every((row) => list.contains(row))).toBe(true);
    expect(list.textContent).not.toContain(KEY);
    expect(list.textContent).not.toContain(OWN);
    // The exchange is done (a pinned key, the alarm answered): no step either.
    expect(screen.queryByTestId("e2e-step")).toBeNull();
  });

  // issue 2513 — the ciphertext view: each message reads as the payloads it
  // went over IRC as, on the line it holds in the plaintext view, so the
  // unread marker and the delivery state stay on it.
  it("in the ciphertext view each message reads as the payloads it travelled as, on its own line; the plaintext comes back with the toggle (issue 2513)", () => {
    const read = {
      verb: "msg",
      msgid: "cXV1eHF1dXh",
      payload: '{"ck":"y","bodies":{"d":"e"}}',
    } as const;
    const sent = {
      verb: "pkmsg",
      msgid: "Zm9vYmFyYmF",
      payload: '{"id":{},"bodies":{"a":"b"}}',
    } as const;
    const again = {
      verb: "msg",
      msgid: "YmF6cXV4cXV",
      payload: '{"ck":"x","bodies":{"a":"c"}}',
    } as const;
    const lost = {
      verb: "pkmsg",
      msgid: "bG9zdGxvc3R",
      payload: '{"id":{},"bodies":{"f":"g"}}',
    } as const;
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "ciao", wire: [read] },
      { kind: "out", id: "2", at, body: "twice", state: "sent", reason: null, wire: [sent, again] },
      { kind: "out", id: "3", at, body: "later", state: "queued", reason: null },
      { kind: "undecryptable", id: "4", at, nick: "Bob", wire: [lost] },
      // Kept before this device kept ciphertext: there is none to show.
      { kind: "in", id: "5", at, nick: "Bob", ed25519: KEY, body: "old" },
      { kind: "pinned", id: "6", at, nick: "Bob", ed25519: KEY },
      { kind: "out", id: "7", at, body: "huge", state: "failed", reason: "too-large" },
      // A copy from one of our other devices: it crossed, elsewhere.
      { kind: "out", id: "8", at, body: "copied", state: "sent", reason: null },
    ]);
    renderPane();
    const plaintext = lines().map((row) => row.textContent);

    // Another chat's toggle is not this one's.
    setWireView("azzurra/carol");
    expect(lines().map((row) => row.textContent)).toEqual(plaintext);
    setWireView("libera/bob");
    expect(lines().map((row) => row.textContent)).toEqual(plaintext);

    setWireView("azzurra/bob");
    const shown = lines();
    expect(shown.map(line)).toEqual([
      "privmsg <Bob>",
      "privmsg <alice>",
      "privmsg <alice>",
      "privmsg <Bob>",
      "privmsg <Bob>",
      "privmsg <alice>",
      "privmsg <alice>",
    ]);
    expect(shown.map(body)).toEqual([
      `E2E MSG cXV1eHF1dXh {"ck":"y","bodies":{"d":"e"}}`,
      `E2E PKMSG Zm9vYmFyYmF {"id":{},"bodies":{"a":"b"}}\nE2E MSG YmF6cXV4cXV {"ck":"x","bodies":{"a":"c"}}`,
      // Not sent: no ciphertext anywhere, and the line's state says why.
      UNSENT,
      `E2E PKMSG bG9zdGxvc3R {"id":{},"bodies":{"f":"g"}}`,
      NO_CIPHERTEXT,
      UNSENT,
      NO_CIPHERTEXT,
    ]);
    // The delivery state still says where a message is, and no plaintext shows.
    expect(shown[2]?.textContent).toContain("waiting for keys");
    expect(shown[5]?.textContent).toContain("not sent: it is too large");
    const list = within("e2e-pane").querySelector("[data-testid=scrollback]") as HTMLElement;
    for (const text of ["ciao", "twice", "later", "old", "huge", "copied"]) {
      expect(list.textContent).not.toContain(text);
    }

    setWireView(null);
    expect(lines().map((row) => row.textContent)).toEqual(plaintext);
  });

  // issue 2513 — the search filters the lines as shown: in the ciphertext view
  // that is the ciphertext (a msgid finds its message), never the plaintext
  // behind it, and a message that could not be read is one of them there.
  it("in the ciphertext view the search looks in the ciphertext, not the plaintext (issue 2513)", () => {
    const wire = (msgid: string) => [{ verb: "msg" as const, msgid, payload: '{"ck":"z"}' }];
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      {
        kind: "in",
        id: "1",
        at,
        nick: "Bob",
        ed25519: KEY,
        body: "the codes",
        wire: wire("Q29kZXNjb2R"),
      },
      {
        kind: "out",
        id: "2",
        at,
        body: "which codes?",
        state: "sent",
        reason: null,
        wire: wire("V2hpY2hjb2R"),
      },
      { kind: "undecryptable", id: "3", at, nick: "Bob", wire: wire("TG9zdGxvc3R") },
    ]);
    setWireView("azzurra/bob");
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-search-toggle"));
    const input = screen.getByTestId("e2e-search-input") as HTMLInputElement;

    fireEvent.input(input, { target: { value: "codes" } });
    expect(lines()).toEqual([]);
    expect(screen.getByTestId("e2e-search-count").textContent).toBe("0 of 3 messages");

    fireEvent.input(input, { target: { value: "v2hpy2hjb2r" } });
    expect(lines().map(body)).toEqual([`E2E MSG V2hpY2hjb2R {"ck":"z"}`]);

    fireEvent.input(input, { target: { value: "TG9zdGxvc3R" } });
    expect(lines().map(line)).toEqual(["privmsg <Bob>"]);
    expect(screen.getByTestId("e2e-search-count").textContent).toBe("1 of 3 messages");
  });

  // issue 2536 — `/me` in an encrypted query rides inside the message as a
  // CTCP ACTION, and either side's line is the scrollback's action line, as
  // in any query, still marked encrypted and still carrying its state.
  it("a message carrying an ACTION is the scrollback's action line, the peer's and ours", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "\x01ACTION waves\x01" },
      { kind: "out", id: "2", at, body: "\x01ACTION waves back\x01", state: "sent", reason: null },
      { kind: "out", id: "3", at, body: "ACTION is a word", state: "sent", reason: null },
    ]);
    renderPane();
    const shown = lines();
    expect(shown.map((row) => row.dataset.kind)).toEqual(["action", "action", "privmsg"]);
    expect(body(shown[0])).toBe("* Bob waves");
    expect(body(shown[1])).toBe("* alice waves back");
    expect(body(shown[2])).toBe("ACTION is a word");
    expect(shown.every((row) => row.querySelector(".encrypted-marker") !== null)).toBe(true);
    expect(shown[1]?.querySelector("[data-testid=e2e-row-state]")?.getAttribute("data-state")).toBe(
      "sent",
    );
  });

  // issues 2513 + 2536 — the ciphertext view shows what crossed IRC, and an
  // ACTION crossed as payloads like any message: its line is the payloads,
  // never the action line, and the `/me` behind it does not show.
  it("in the ciphertext view a message carrying an ACTION is the payloads it crossed as, not an action line", () => {
    const sent = {
      verb: "msg",
      msgid: "QWN0aW9uYWN",
      payload: '{"ck":"w","bodies":{"a":"b"}}',
    } as const;
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      {
        kind: "out",
        id: "1",
        at,
        body: "\x01ACTION waves\x01",
        state: "sent",
        reason: null,
        wire: [sent],
      },
    ]);
    setWireView("azzurra/bob");
    renderPane();
    const shown = lines();

    expect(shown.map(line)).toEqual(["privmsg <alice>"]);
    expect(shown.map(body)).toEqual([`E2E MSG QWN0aW9uYWN {"ck":"w","bodies":{"a":"b"}}`]);
    expect(shown[0]?.textContent).not.toContain("waves");
  });

  // In any query a click on the peer's nick lands in the window already
  // open; here that is this one, never the plaintext query beside it. Any
  // other nick opens its query, as on every line.
  it("a click on the peer's nick stays in the encrypted window; ours opens our query", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "ciao" },
      { kind: "out", id: "2", at, body: "ciao bob", state: "sent", reason: null },
    ]);
    renderPane();
    const [theirs, ours] = lines();
    fireEvent.click(theirs?.querySelector(".scrollback-sender") as HTMLElement);
    expect(openQueryWindowState).not.toHaveBeenCalled();

    fireEvent.click(ours?.querySelector(".scrollback-sender") as HTMLElement);
    expect(openQueryWindowState).toHaveBeenCalledWith(7, "alice", expect.any(String));
  });

  // A verb from a nick's menu answers in the plain query with the peer, as it
  // would from any query window (issue 2498), never here: the window a
  // command typed in it runs in too (issue 2536).
  it("a nick's menu answers in the plain query with the peer, never in the encrypted window", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([{ kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "ciao" }]);
    renderPane();
    fireEvent.contextMenu(lines()[0]?.querySelector(".scrollback-sender") as HTMLElement);
    pressAndClick(screen.getByRole("button", { name: /^ctcp ▸$/i }));
    pressAndClick(screen.getByRole("button", { name: /^version$/i }));

    expect(sendCtcpQuery).toHaveBeenCalledWith(
      expect.objectContaining({ sourceChannel: "bob", targetNick: "Bob", verb: "VERSION" }),
    );
  });

  it("draws no line while our nick is unknown: an outgoing one would name nobody", () => {
    setRows([{ kind: "out", id: "2", at, body: "ciao bob", state: "sent", reason: null }]);
    render(() => (
      <EncryptedChatPane
        networkSlug="azzurra"
        nick="bob"
        ownNick={null}
        windowsOpener={null}
        railOpener={null}
        onDialogOpen={null}
      />
    ));
    expect(lines()).toEqual([]);
  });

  it("a message written with another key than the nick's pinned one is marked, the key in its label", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "from the pinned key" },
      { kind: "in", id: "2", at, nick: "Bob", ed25519: OWN, body: "from another" },
    ]);
    renderPane();
    const [pinned, other] = lines();
    expect(pinned?.querySelector("[data-testid=e2e-row-other-key]")).toBeNull();
    expect(
      other?.querySelector("[data-testid=e2e-row-other-key]")?.getAttribute("aria-label"),
    ).toBe(`written with another key: ${OWN}`);
  });

  // issue 2589 — a body of several lines (typed with Shift+Enter, or pasted)
  // is one message, and its line breaks reach the line, sent and received:
  // the scrollback's line keeps them (`white-space: pre-wrap`), so it reads
  // as one line per line break. jsdom lays nothing out, so this reads the
  // text and the rule; the lines as painted are the e2e's
  // (issue2589-encrypted-shift-enter.spec.ts).
  it("a body of several lines is one line of the chat, its line breaks kept, ours and the peer's", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "riga uno\nriga due" },
      { kind: "out", id: "2", at, body: "ciao\ncome va", state: "sent", reason: null },
    ]);
    renderPane();
    const shown = lines();
    expect(shown.map(line)).toEqual(["privmsg <Bob>", "privmsg <alice>"]);
    expect(body(shown[0])).toBe("riga uno\nriga due");
    expect(body(shown[1])).toBe("ciao\ncome va");
    for (const row of shown) expect(row.classList.contains("scrollback-line")).toBe(true);
    expect(ruleBody(".scrollback-line")).toMatch(/white-space:\s*pre-wrap/);
  });

  // issue 2512 — the scrollback pane any query has: the window opens on the
  // unread marker, and the chat is read once its last line has been seen with
  // the page visible. The chat counts what is unread, so the marker sits
  // after the line the count starts behind: a key event the badge counts (an
  // alarm) is no line, and one it does not count (a pin) is passed over.
  it("opens on the unread marker, and reads the chat once its last line is seen", async () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setChat({ nick: "Bob", open: true, unread: 3 });
    setRows([
      { kind: "pinned", id: "p", at, nick: "Bob", ed25519: KEY },
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "uno" },
      { kind: "in", id: "2", at, nick: "Bob", ed25519: KEY, body: "due" },
      { kind: "in", id: "3", at, nick: "Bob", ed25519: KEY, body: "tre" },
      { kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN },
    ]);
    renderPane();
    const marker = within("e2e-pane").querySelector("[data-testid=unread-marker]") as HTMLElement;
    expect(marker.textContent).toContain("2 unread messages");
    expect(body(marker.nextElementSibling as HTMLElement)).toBe("due");

    await waitFor(() => expect(readEncryptedChat).toHaveBeenCalledWith("azzurra", "bob"), {
      timeout: 2_000,
    });
  });

  // jsdom lays nothing out, so the window is read as a screen would show it:
  // lines 100px tall in a 150px viewport, scrolled to `scrollTop`, which the
  // pane cannot move (a phone's reader holds it).
  const screenAt = (top: { value: number }) => {
    const height = 100;
    const lineIndex = (el: HTMLElement) =>
      Array.from(
        el.closest("[data-testid=scrollback]")?.querySelectorAll(".scrollback-line") ?? [],
      ).indexOf(el);
    const restores = [
      stage(
        "offsetTop",
        (el) => (el.classList.contains("scrollback-line") ? lineIndex(el) * height : undefined),
        null,
      ),
      stage(
        "offsetHeight",
        (el) => (el.classList.contains("scrollback-line") ? height : undefined),
        null,
      ),
      stage("clientHeight", (el) => (isList(el) ? 150 : undefined), null),
      stage(
        "scrollHeight",
        (el) => (isList(el) ? el.querySelectorAll(".scrollback-line").length * height : undefined),
        null,
      ),
      stage("scrollTop", (el) => (isList(el) ? top.value : undefined), null),
    ];
    return () => {
      for (const restore of restores) restore();
    };
  };

  it("reads the chat once its last line has been seen, never while the reader is above it", async () => {
    const top = { value: 0 };
    const restore = screenAt(top);
    try {
      setChat({ nick: "Bob", open: true, unread: 3 });
      setRows([
        { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "uno" },
        { kind: "in", id: "2", at, nick: "Bob", ed25519: KEY, body: "due" },
        { kind: "in", id: "3", at, nick: "Bob", ed25519: KEY, body: "tre" },
      ]);
      renderPane();
      const list = within("e2e-pane").querySelector("[data-testid=scrollback]") as HTMLElement;
      // Seen: the first line only.
      list.dispatchEvent(new Event("pointerdown", { bubbles: true }));
      list.dispatchEvent(new Event("scroll"));
      await new Promise((resolve) => setTimeout(resolve, 900));
      expect(readEncryptedChat).not.toHaveBeenCalled();

      // Down to the last line.
      top.value = 150;
      list.dispatchEvent(new Event("pointerdown", { bubbles: true }));
      list.dispatchEvent(new Event("scroll"));
      await waitFor(() => expect(readEncryptedChat).toHaveBeenCalledWith("azzurra", "bob"), {
        timeout: 2_000,
      });
    } finally {
      restore();
    }
  });

  // The device holds every line of the chat and grappa's scrollback none:
  // nothing in the window asks grappa for more, which would ask it for a
  // window it has never heard of.
  it("asks grappa's scrollback for nothing: no older page at the top, no catch-up on the way back", async () => {
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "uno" },
      { kind: "in", id: "2", at, nick: "Bob", ed25519: KEY, body: "due" },
    ]);
    renderPane();
    const list = within("e2e-pane").querySelector("[data-testid=scrollback]") as HTMLElement;
    list.dispatchEvent(new Event("pointerdown", { bubbles: true }));
    list.scrollTop = 0;
    list.dispatchEvent(new Event("scroll"));
    setVisible(false);
    setVisible(true);
    await new Promise((resolve) => setTimeout(resolve, 0));

    expect(loadMore).not.toHaveBeenCalled();
    expect(loadNewer).not.toHaveBeenCalled();
    expect(refreshScrollback).not.toHaveBeenCalled();
  });

  it("reads nothing while the page is hidden, and the chat once it shows", async () => {
    setVisible(false);
    setChat({ nick: "Bob", open: true, unread: 1 });
    setRows([{ kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "ciao" }]);
    renderPane();
    await new Promise((resolve) => setTimeout(resolve, 900));
    expect(readEncryptedChat).not.toHaveBeenCalled();

    setVisible(true);
    await waitFor(() => expect(readEncryptedChat).toHaveBeenCalledWith("azzurra", "bob"), {
      timeout: 2_000,
    });
  });

  // issue 2509 — rows not yet loaded are no "no line": a chat whose messages
  // the device has not read back yet must not be marked read unseen.
  it("reads nothing while the chat's rows are still loading", async () => {
    setChat({ nick: "Bob", open: true, unread: 2 });
    setRows(undefined);
    renderPane();
    await new Promise((resolve) => setTimeout(resolve, 900));
    expect(readEncryptedChat).not.toHaveBeenCalled();
  });

  // issue 2509 — a chat whose unread is a key event and no line (an alarm on
  // its card, the peer asking to compare emoji in its dialog) has no last line
  // to see: the window shown is what reads it. Left unread, it would be a
  // next-active stop no jump could clear.
  it.each([
    ["a key alarm", { kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN }],
    [
      "the peer asking to compare emoji",
      { kind: "sas_asked", id: "s", at, nick: "Bob", by: "peer" },
    ],
  ] satisfies [string, ChatRow][])(
    "reads a chat with no line whose unread is %s, once the page shows",
    async (_what, step) => {
      setTrust({ master: KEY, verified: false, devices: 1 });
      setVisible(false);
      setChat({ nick: "Bob", open: true, unread: 1 });
      setRows([{ kind: "pinned", id: "p", at, nick: "Bob", ed25519: KEY }, step]);
      renderPane();
      await new Promise((resolve) => setTimeout(resolve, 900));
      expect(readEncryptedChat).not.toHaveBeenCalled();

      setVisible(true);
      await waitFor(() => expect(readEncryptedChat).toHaveBeenCalledWith("azzurra", "bob"), {
        timeout: 2_000,
      });
    },
  );
});

// The key exchange is done once the nick has a pinned key and no alarm is
// open, verified or not (vjt's ruling 1). Until then the chat body shows the
// one step still needed, and only that.
describe("EncryptedChatPane, the key-exchange step", () => {
  // issue 2507 (vjt): the chat area holds no key to copy: the card says what
  // to do, and our own key is the rail's. Issue 2544: a bot's key is taken as
  // any other and verified by comparing it, so nothing anywhere pastes one.
  it("no key yet: says what to do in words, leaves our key to the rail, and nothing pastes one", () => {
    renderPane();
    const step = within("e2e-step");
    expect(step.dataset.step).toBe("no-key");
    expect(step.textContent).toContain("no keys exchanged with Bob yet");
    expect(step.textContent).toContain("side panel");
    expect(step.textContent).toContain("verify it");

    expect(within("e2e-pane").querySelector("input")).toBeNull();
    expect(within("e2e-rail").querySelector("input")).toBeNull();
    expect(step.querySelector("button")).toBeNull();
    expect(within("e2e-rail").contains(screen.getByTestId("e2e-own-identity-copy"))).toBe(true);
    // Nothing to verify yet.
    expect(screen.queryByTestId("e2e-peer-verify")).toBeNull();

    // Pinned, taken on first use or by hand: done, verified or not.
    setTrust({ master: KEY, verified: false, devices: 1 });
    expect(screen.queryByTestId("e2e-step")).toBeNull();
  });

  it("shows no step before the chat is loaded: a pinned peer never flashes as one with no key", () => {
    setRows(undefined);
    renderPane();
    expect(screen.queryByTestId("e2e-step")).toBeNull();

    setRows([]);
    expect(within("e2e-step").dataset.step).toBe("no-key");
  });

  // issue 2544 (vjt): either the new key is theirs, or someone is in the
  // middle and the chat must be closed; pasting another key fixes neither.
  it("an open alarm: the card says to take the new key or close the chat, and nothing pastes a key", () => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    setRows([{ kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN }]);
    renderPane();

    expect(within("e2e-step").dataset.step).toBe("alarm");
    expect(within("e2e-step").textContent).toContain("take the new key and verify it");
    expect(within("e2e-step").textContent).toContain("delete this chat");
    expect(within("e2e-pane").querySelector("input")).toBeNull();
    expect(within("e2e-rail").querySelector("input")).toBeNull();
    // The alarm is answered first: the pinned key offers no verify meanwhile.
    expect(screen.queryByTestId("e2e-peer-verify")).toBeNull();
  });

  it("an open alarm: the card and the rail both take the new key, unverified, until it is answered", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([{ kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN }]);
    renderPane();
    expect(within("e2e-step").dataset.step).toBe("alarm");
    expect(within("e2e-step").textContent).not.toContain(OWN);
    expect(screen.getByTestId("e2e-rail-alarm-key").textContent).toBe(OWN);
    // Red as an alarm: a rule of its own, after `.e2e-key`'s colour it beats
    // at the same specificity (jsdom applies no stylesheet: read the sheet).
    expect(screen.getByTestId("e2e-rail-alarm-key").classList.contains("e2e-key-alarm")).toBe(true);
    expect(ruleBody(".e2e-key-alarm")).toMatch(/color:\s*var\(--error/);
    expect(themeCss.indexOf("\n.e2e-key-alarm {")).toBeGreaterThan(
      themeCss.indexOf("\n.e2e-key {"),
    );

    fireEvent.click(screen.getByTestId("e2e-alarm-accept"));
    expect(pinEncryptedKey).toHaveBeenCalledWith("azzurra", "bob", OWN, false);
    fireEvent.click(screen.getByTestId("e2e-rail-alarm-accept"));
    expect(pinEncryptedKey).toHaveBeenCalledTimes(2);

    setRows([
      { kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN },
      { kind: "accepted", id: "b", at, nick: "Bob", ed25519: OWN },
    ]);
    setTrust({ master: OWN, verified: false, devices: 1 });
    expect(screen.queryByTestId("e2e-step")).toBeNull();
    expect(screen.queryByTestId("e2e-alarm-accept")).toBeNull();
    expect(screen.queryByTestId("e2e-rail-alarm-accept")).toBeNull();
  });
});

// issue 2491: a message none of the peer's devices could read leaves a card,
// and asking for their keys again is the user's tap, never the window's.
describe("EncryptedChatPane, a message the peer could not read", () => {
  const unreadable: ChatRow = {
    kind: "out",
    id: "o",
    at,
    body: "still there?",
    state: "failed",
    reason: "unreadable",
  };
  const rekey = (phase: "asked" | "renewed" | "unanswered"): ChatRow => ({
    kind: "rekey",
    id: `r-${phase}`,
    at,
    nick: "Bob",
    phase,
  });

  beforeEach(() => {
    setTrust({ master: KEY, verified: true, devices: 1 });
  });

  it("says why on the row, and the card says what may have happened and asks for their keys only on a tap", () => {
    setRows([unreadable]);
    renderPane();

    expect(within("e2e-row-state").textContent).toBe(
      "not sent: none of the peer's devices can read it",
    );
    const step = within("e2e-step");
    expect(step.dataset.step).toBe("unreadable");
    expect(step.textContent).toContain("Bob could not read your last message");
    expect(step.textContent).toContain("someone else may be using the nick");
    expect(rekeyEncrypted).not.toHaveBeenCalled();
    // The compose line stays usable.
    expect(composeShut()).toBe(false);

    fireEvent.click(screen.getByTestId("e2e-rekey"));

    expect(rekeyEncrypted).toHaveBeenCalledWith("azzurra", "bob");
  });

  it("waits for the keys with no button, says when none came and offers to ask again, and goes once they did", () => {
    setRows([unreadable, rekey("asked")]);
    renderPane();
    expect(within("e2e-step").dataset.step).toBe("rekey-asked");
    expect(within("e2e-step").textContent).toBe("waiting for Bob's keys…");
    expect(screen.queryByTestId("e2e-rekey")).toBeNull();

    setRows([unreadable, rekey("asked"), rekey("unanswered")]);
    expect(within("e2e-step").dataset.step).toBe("rekey-unanswered");
    expect(within("e2e-step").textContent).toContain("Bob sent no keys");
    fireEvent.click(screen.getByTestId("e2e-rekey"));
    expect(rekeyEncrypted).toHaveBeenCalledWith("azzurra", "bob");

    setRows([unreadable, rekey("asked"), rekey("renewed")]);
    expect(screen.queryByTestId("e2e-step")).toBeNull();
  });

  it("gives way to the key alarm their new key raises", () => {
    setRows([
      unreadable,
      rekey("asked"),
      { kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN },
    ]);
    renderPane();
    expect(within("e2e-step").dataset.step).toBe("alarm");
  });
});

// The emoji comparison runs in the chat window, modal-like (vjt's ruling 2):
// it covers the body, and nothing is sent until it ends. Issue 2507 (vjt's
// ruling): it starts from one tap on the top bar's badge, `not verified` or
// `verified` (to check again), and from nowhere else.
describe("EncryptedChatPane, the emoji comparison", () => {
  // The button the badge sits in, if it is one.
  const door = () => screen.getByTestId("e2e-peer-trust").closest("button");

  const keyDialog = () => screen.queryByTestId("e2e-key-dialog");
  const content = () => within("e2e-pane").querySelector(".e2e-body-content") as HTMLElement;

  // issue 2544 (vjt's ruling): the tap shows the key, the full 256 bits, to
  // compare out of band; the emoji are a 42-bit summary, offered only as the
  // synchronous comparison, and only for a key not verified yet. The handler
  // sits on the button, so a keyboard's Enter or Space reaches it: the test
  // clicks the button, not the badge inside it.
  it("not verified: a tap on the badge shows the whole key, verify, and the emoji comparison second", async () => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    const bar = within("e2e-pane").querySelector("header") as HTMLElement;
    expect(bar.contains(door())).toBe(true);
    expect(door()?.getAttribute("aria-label")).toBe("not verified: show Bob's key");
    expect(keyDialog()).toBeNull();

    fireEvent.click(door() as HTMLButtonElement);
    const dialog = keyDialog() as HTMLElement;
    expect(dialog.getAttribute("role")).toBe("dialog");
    expect(dialog.textContent).toContain("Bob's key");
    expect(screen.getByTestId("e2e-key-dialog-key").textContent).toBe(KEY);
    expect(KEY).toHaveLength(43);
    expect(document.activeElement).toBe(dialog);
    expect(content().inert).toBe(true);
    expect(within("e2e-pane").querySelector(".e2e-body")?.contains(dialog)).toBe(true);
    // The tap starts nothing by itself.
    expect(verifyEncrypted).not.toHaveBeenCalled();
    const actions = Array.from(dialog.querySelectorAll("button")).map((b) => b.dataset.testid);
    expect(actions).toEqual(["e2e-key-verify", "e2e-key-compare", "e2e-key-close"]);

    // Verify: the shown key pinned again, verified, and the dialog goes.
    fireEvent.click(screen.getByTestId("e2e-key-verify"));
    expect(pinEncryptedKey).toHaveBeenCalledWith("azzurra", "bob", KEY, true);
    await waitFor(() => expect(keyDialog()).toBeNull());
    expect(content().inert).toBe(false);

    // The emoji comparison, the second action: the dialog gives way to it.
    fireEvent.click(door() as HTMLButtonElement);
    fireEvent.click(screen.getByTestId("e2e-key-compare"));
    expect(verifyEncrypted).toHaveBeenCalledWith("azzurra", "bob", "start");
    expect(keyDialog()).toBeNull();
  });

  it("verified, however it was: a tap on the badge shows the whole key and nothing to do with it", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "accepted", id: "a", at, nick: "Bob", ed25519: KEY },
      { kind: "verified", id: "v", at, nick: "Bob", ed25519: KEY },
    ]);
    renderPane();
    expect(door()?.getAttribute("aria-label")).toBe("verified: show Bob's key");
    fireEvent.click(door() as HTMLButtonElement);
    expect(screen.getByTestId("e2e-key-dialog-key").textContent).toBe(KEY);
    expect(screen.queryByTestId("e2e-key-verify")).toBeNull();
    expect(screen.queryByTestId("e2e-key-compare")).toBeNull();
    expect(screen.queryByTestId("e2e-sas-emoji")).toBeNull();

    // Close, and the focus goes back to the badge.
    fireEvent.click(screen.getByTestId("e2e-key-close"));
    expect(keyDialog()).toBeNull();
    expect(document.activeElement).toBe(door());

    // Pinned by hand, or no row left to say how: the same.
    for (const rowsNow of [[{ kind: "pinned", id: "p", at, nick: "Bob", ed25519: KEY }], []]) {
      setRows(rowsNow as ChatRow[]);
      fireEvent.click(door() as HTMLButtonElement);
      expect(screen.getByTestId("e2e-key-dialog-key").textContent).toBe(KEY);
      expect(screen.queryByTestId("e2e-key-compare")).toBeNull();
      fireEvent.click(screen.getByTestId("e2e-key-close"));
    }
    expect(verifyEncrypted).not.toHaveBeenCalled();
  });

  // It covers the scrollback: a covering overlay, whose Esc comes through
  // the shared stack the one global keydown listener runs.
  it("Esc closes the key, and a comparison the peer asks for meanwhile takes its place", async () => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    fireEvent.click(door() as HTMLButtonElement);
    await waitFor(() => expect(overlayEscapeDepth()).toBe(1));
    expect(overlayCount()).toBe(1);
    expect(runTopmostOverlayEscape()).toBe(true);
    expect(keyDialog()).toBeNull();
    expect(document.activeElement).toBe(door());
    expect(overlayEscapeDepth()).toBe(0);
    expect(overlayCount()).toBe(0);

    fireEvent.click(door() as HTMLButtonElement);
    setSas(view({ role: "b", phase: "asked", here: false }));
    expect(keyDialog()).toBeNull();
    expect(screen.getByTestId("e2e-sas")).toBeTruthy();
    // Over, the key does not come back by itself.
    setSas(null);
    expect(keyDialog()).toBeNull();
  });

  // The pin is a round trip: one that lands once the dialog it came from is
  // gone closes nothing, not even the dialog opened since.
  it("a verify that lands after its dialog closed leaves the one opened since alone", async () => {
    let land: (outcome: string) => void = () => undefined;
    pinEncryptedKey.mockReturnValue(new Promise((resolve) => (land = resolve)));
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    fireEvent.click(door() as HTMLButtonElement);
    fireEvent.click(screen.getByTestId("e2e-key-verify"));
    fireEvent.click(screen.getByTestId("e2e-key-close"));
    fireEvent.click(door() as HTMLButtonElement);
    const reopened = keyDialog();
    expect(reopened).not.toBeNull();

    land("pinned");
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(keyDialog()).toBe(reopened);
    expect(document.activeElement).toBe(reopened);
  });

  // Measured on both phone projects (CI): the refresh the pin sets off lands
  // before the pin answers, so the button goes with the unverified state
  // while its dialog is still open.
  it("a verify whose key reads verified before the pin answers still closes its dialog", async () => {
    let land: (outcome: string) => void = () => undefined;
    pinEncryptedKey.mockReturnValue(new Promise((resolve) => (land = resolve)));
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    fireEvent.click(door() as HTMLButtonElement);
    fireEvent.click(screen.getByTestId("e2e-key-verify"));
    setTrust({ master: KEY, verified: true, devices: 1 });
    expect(screen.queryByTestId("e2e-key-verify")).toBeNull();

    land("pinned");
    await waitFor(() => expect(keyDialog()).toBeNull());
    expect(document.activeElement).toBe(door());
  });

  it("a verify that fails keeps the key on screen and says what failed", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    pinEncryptedKey.mockRejectedValue(new Error("the network is gone"));
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    fireEvent.click(door() as HTMLButtonElement);
    fireEvent.click(screen.getByTestId("e2e-key-verify"));
    expect((await screen.findByTestId("e2e-key-verify-error")).textContent).toContain(
      "the network is gone",
    );
    expect(keyDialog()).not.toBeNull();
    expect(warn).toHaveBeenCalled();
    warn.mockRestore();
  });

  it("the rail starts no comparison: none of its buttons does", () => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    const buttons = within("e2e-rail").querySelectorAll("button");
    expect(buttons.length).toBeGreaterThan(0);
    for (const button of buttons) fireEvent.click(button);
    expect(verifyEncrypted).not.toHaveBeenCalled();
  });

  it("the badge is no door with no key pinned, an alarm open, a comparison running, or the identity elsewhere", () => {
    renderPane();
    expect(door()).toBeNull();

    setTrust({ master: KEY, verified: false, devices: 1 });
    expect(door()).not.toBeNull();
    setRows([{ kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN }]);
    expect(door()).toBeNull();

    setRows([]);
    setSas(view({ phase: "started" }));
    expect(door()).toBeNull();

    setSas(null);
    setElsewhere("no-keys");
    expect(door()).toBeNull();
    fireEvent.click(screen.getByTestId("e2e-peer-trust"));
    expect(verifyEncrypted).not.toHaveBeenCalled();
  });

  const view = (over: Partial<SasView>): SasView => ({
    role: "a",
    phase: "started",
    confirmed: false,
    here: true,
    emoji: null,
    ...over,
  });

  it.each([
    [view({ phase: "started" }), "waiting", "A bot never answers: compare the key it prints"],
    [view({ phase: "keyed" }), "waiting", "waiting for Bob to accept"],
    [view({ role: "b", phase: "asked", here: false }), "asked", "Bob asks to compare emoji"],
    [view({ role: "b", phase: "accepted" }), "exchanging", "exchanging keys with Bob"],
    [view({ phase: "compare", here: false }), "elsewhere", "open in another tab"],
    [view({ phase: "compare", confirmed: true }), "confirmed", "waiting for Bob to confirm"],
  ])("a SAS (%o) reads %s, and can be cancelled", (shown, phase, text) => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    setSas(shown);
    renderPane();
    const dialog = screen.getByTestId("e2e-sas");
    expect(dialog.dataset.phase).toBe(phase);
    expect(dialog.textContent).toContain(text);
    expect(door()).toBeNull();

    fireEvent.click(screen.getByTestId("e2e-sas-cancel"));
    expect(verifyEncrypted).toHaveBeenCalledWith("azzurra", "bob", "cancel");
  });

  it("covers the chat body as a dialog: the body is inert and nothing is sent until it ends", async () => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    const input = composer();
    type("not yet");
    const content = within("e2e-pane").querySelector(".e2e-body-content") as HTMLElement;
    expect(content.contains(input)).toBe(true);
    expect(content.inert).toBe(false);

    input.focus();
    setSas(view({ role: "b", phase: "asked", here: false }));
    const dialog = screen.getByRole("dialog");
    // Scoped to the pane: the top bar and the rail stay usable (the wait
    // says to verify a bot's key by hand), so it claims no modality over
    // them, and the focus the inert compose line loses moves into it.
    expect(dialog.hasAttribute("aria-modal")).toBe(false);
    expect(document.activeElement).toBe(dialog);
    expect(dialog.textContent).toContain("compare emoji with Bob");
    expect(within("e2e-pane").querySelector(".e2e-body")?.contains(dialog)).toBe(true);
    expect(content.inert).toBe(true);

    // Over: the draft is still there, and goes.
    setSas(null);
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(content.inert).toBe(false);
    expect(input.value).toBe("not yet");
    enter();
    await waitFor(() => expect(sendEncrypted).toHaveBeenCalledWith("azzurra", "bob", "not yet"));
  });

  it("a request is accepted from the dialog", () => {
    setSas(view({ role: "b", phase: "asked", here: false }));
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-sas-accept"));
    expect(verifyEncrypted).toHaveBeenCalledWith("azzurra", "bob", "accept");
  });

  it("shows the 7 emoji in order, each with its name, and sends the human's answer", () => {
    const emoji = [0, 29, 63, 1, 2, 3, 4];
    setSas(view({ phase: "compare", emoji }));
    renderPane();

    expect(screen.getByTestId("e2e-sas").dataset.phase).toBe("compare");
    const shown = screen.getAllByTestId("e2e-sas-emoji");
    expect(shown.map((e) => e.dataset.index)).toEqual(emoji.map(String));
    expect(shown.map((e) => e.textContent)).toEqual(
      emoji.map((i) => `${SAS_EMOJI[i]?.[0]}${SAS_EMOJI[i]?.[1]}`),
    );
    expect(shown[0]?.textContent).toBe("🐶Dog");

    fireEvent.click(screen.getByTestId("e2e-sas-match"));
    expect(verifyEncrypted).toHaveBeenCalledWith("azzurra", "bob", "match");
    fireEvent.click(screen.getByTestId("e2e-sas-mismatch"));
    expect(verifyEncrypted).toHaveBeenCalledWith("azzurra", "bob", "mismatch");
  });

  it("while the emoji are worked out, the comparison reads as exchanging keys", () => {
    setSas(view({ phase: "compare", emoji: null }));
    renderPane();
    expect(screen.getByTestId("e2e-sas").dataset.phase).toBe("exchanging");
    expect(screen.queryByTestId("e2e-sas-match")).toBeNull();
  });

  it.each([
    [{ kind: "verified", id: "v", at, nick: "Bob", ed25519: KEY }, "matched"],
    [
      { kind: "sas_cancelled", id: "c", at, nick: "Bob", by: "you", reason: "mismatch" },
      "stopped: the emoji did not match",
    ],
    [
      { kind: "sas_cancelled", id: "c", at, nick: "Bob", by: "peer", reason: "its own words" },
      'stopped by them: "its own words"',
    ],
    // issue 2457: another device of this account answered the request; nobody
    // stopped it, them least of all.
    [
      { kind: "sas_cancelled", id: "c", at, nick: "Bob", by: "peer", reason: "other-device" },
      "answered on another device",
    ],
  ] as [ChatRow, string][])("the rail says how the last comparison ended (%o)", (last, text) => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    setRows([{ kind: "sas_asked", id: "a", at, nick: "Bob", by: "you" }, last]);
    renderPane();
    expect(screen.getByTestId("e2e-rail-comparison").textContent).toBe(text);
  });

  // issue 2453 — a peer's cancel reason is its own string, case kept, and the
  // names of Object.prototype members are valid ones; "bob" runs first as the
  // control.
  it.each(["bob", "constructor", "__proto__", "toString"])(
    "the rail quotes a peer's reason %s, which is not one of ours",
    (reason) => {
      setTrust({ master: KEY, verified: false, devices: 1 });
      setRows([
        { kind: "sas_asked", id: "a", at, nick: "Bob", by: "you" },
        { kind: "sas_cancelled", id: "c", at, nick: "Bob", by: "peer", reason },
      ]);
      renderPane();
      expect(screen.getByTestId("e2e-rail-comparison").textContent).toBe(
        `stopped by them: "${reason}"`,
      );
    },
  );

  it.each([
    ["taken off an alarm", { kind: "accepted", id: "p", at, nick: "Bob", ed25519: OWN }],
    ["pinned by hand", { kind: "pinned", id: "p", at, nick: "Bob", ed25519: OWN }],
  ] as [string, ChatRow][])(
    "a key %s since says nothing of the last comparison: it was the old key's",
    (_how, chosen) => {
      setTrust({ master: OWN, verified: false, devices: 1 });
      setRows([
        { kind: "sas_asked", id: "a", at, nick: "Bob", by: "you" },
        { kind: "verified", id: "v", at, nick: "Bob", ed25519: KEY },
        { kind: "key_alarm", id: "k", at, nick: "Bob", presented: OWN },
        chosen,
      ]);
      renderPane();
      expect(screen.queryByTestId("e2e-rail-comparison")).toBeNull();
    },
  );
});

// issue 2485 — the bot's order challenges are answered without a row; what
// the user sees is the last identity check, compact in the top bar and in
// full in the rail.
describe("EncryptedChatPane, the last identity check", () => {
  const passed: IdentityCheck = {
    at: Date.now(),
    network: "AzzurraNet",
    channel: "#grappa",
    passed: true,
    reason: null,
  };

  it("shows none until a bot first challenges an order", () => {
    renderPane();
    expect(screen.queryByTestId("e2e-check-chip")).toBeNull();
    expect(screen.queryByTestId("e2e-identity-check")).toBeNull();
  });

  it("a passed check: a ✓ in the top bar, and where and when in the rail", () => {
    setChat({ nick: "Bob", open: true, unread: 0, check: passed });
    renderPane();
    const chip = screen.getByTestId("e2e-check-chip");
    expect(chip.dataset.passed).toBe("true");
    expect(chip.textContent).toContain("✓");
    expect(chip.getAttribute("title")).toContain("passed");
    expect(chip.getAttribute("title")).toContain("#grappa on AzzurraNet");

    const full = screen.getByTestId("e2e-identity-check");
    expect(full.dataset.passed).toBe("true");
    expect(full.textContent).toContain("passed");
    expect(full.textContent).toContain("#grappa on AzzurraNet");
  });

  // issue 2511 — on a phone the bar's buttons leave the title too little
  // width for the nick beside the badge: the title is two lines, the nick
  // alone on the first, the badge and the stamp under it.
  it("puts the stamp under the nick, beside the badge, in the title's second line", () => {
    setChat({ nick: "Bob", open: true, unread: 0, check: passed });
    renderPane();
    const lines = within("e2e-pane").querySelectorAll(".e2e-title > .e2e-title-line");
    expect(lines).toHaveLength(2);
    const [first, second] = Array.from(lines);
    expect(first?.querySelector(".e2e-heading")?.textContent).toBe("Bob");
    expect(first?.querySelector("[data-testid=e2e-peer-trust]")).toBeNull();
    expect(second?.querySelector("[data-testid=e2e-peer-trust]")).not.toBeNull();
    expect(second?.querySelector("[data-testid=e2e-check-chip]")).not.toBeNull();
  });

  it("a failed check is red and says why", () => {
    setChat({
      nick: "Bob",
      open: true,
      unread: 0,
      check: { ...passed, passed: false, reason: "other-network" },
    });
    renderPane();
    const chip = screen.getByTestId("e2e-check-chip");
    expect(chip.dataset.passed).toBe("false");
    expect(chip.textContent).toContain("✗");
    expect(chip.classList.contains("e2e-check-failed")).toBe(true);
    expect(chip.getAttribute("title")).toContain("failed");

    const full = screen.getByTestId("e2e-identity-check");
    expect(full.dataset.reason).toBe("other-network");
    expect(full.textContent).toContain("failed");
    expect(full.textContent).toContain("it names another network");
  });

  it("a second failed check replaces the first one whole: its place, not the reason alone", () => {
    const failed: IdentityCheck = { ...passed, passed: false, reason: "other-network" };
    setChat({ nick: "Bob", open: true, unread: 0, check: failed });
    renderPane();
    setChat({
      nick: "Bob",
      open: true,
      unread: 0,
      check: { ...failed, channel: "#sniffo", reason: "not-sent" },
    });
    const full = screen.getByTestId("e2e-identity-check");
    expect(full.textContent).toContain("this cic sent no such line there");
    expect(full.textContent).toContain("#sniffo on AzzurraNet");
    expect(full.textContent).not.toContain("#grappa");
  });

  // A bot encrypts its challenge to every device of the account, and the send
  // log is the device's: a line typed on a sibling device reads `not-sent`
  // here, every time. Not answered HERE, then, and no red alarm over it.
  it("a line this device did not send reads as not answered here, not as a failure", () => {
    setChat({
      nick: "Bob",
      open: true,
      unread: 0,
      check: { ...passed, channel: "Bob", passed: false, reason: "not-sent" },
    });
    renderPane();
    const chip = screen.getByTestId("e2e-check-chip");
    expect(chip.dataset.passed).toBe("false");
    expect(chip.textContent).not.toContain("✗");
    expect(chip.classList.contains("e2e-check-failed")).toBe(false);
    expect(chip.classList.contains("e2e-check-unanswered")).toBe(true);
    expect(chip.getAttribute("title")).toContain("not answered here");

    const full = screen.getByTestId("e2e-identity-check");
    expect(full.dataset.reason).toBe("not-sent");
    expect(full.textContent).toContain("not answered here");
    expect(full.textContent).not.toContain("failed");
    expect(full.querySelector(".e2e-check-failed")).toBeNull();
    expect(full.textContent).toContain("a private message on AzzurraNet");
    expect(full.textContent).toContain("this cic sent no such line there in the last 30 s");
  });
});

describe("EncryptedChatPane, the rail", () => {
  // issue 2499 — the key sections mount inside the query context, whose
  // heading names the conversation: one of their own would read twice.
  it("carries no heading of its own: the query context it mounts in has one", () => {
    renderPane();
    expect(within("e2e-rail").querySelector(".rail-query-heading")).toBeNull();
  });

  it("shows the master the peer's nick is pinned to, and how many of its devices are trusted", () => {
    renderPane();
    expect(screen.getByTestId("e2e-peer-key").textContent).toBe("none yet");
    expect(screen.queryByTestId("e2e-peer-devices")).toBeNull();

    setTrust({ master: KEY, verified: false, devices: 2 });
    expect(screen.getByTestId("e2e-peer-key").textContent).toBe(KEY);
    expect(screen.getByTestId("e2e-peer-devices").textContent).toBe("2 devices");

    setTrust({ master: KEY, verified: false, devices: 1 });
    expect(screen.getByTestId("e2e-peer-devices").textContent).toBe("1 device");
    expect(within("e2e-rail").contains(screen.getByTestId("e2e-peer-key"))).toBe(true);
  });

  it("shows our own key, our master, and copies it", async () => {
    renderPane();
    expect(screen.getByTestId("e2e-own-identity").textContent).toBe(OWN);
    fireEvent.click(screen.getByTestId("e2e-own-identity-copy"));
    expect(copyText).toHaveBeenCalledWith(OWN);
  });

  it("offers add a device only on the master's browser, and a hint elsewhere", async () => {
    const view = renderPane();
    expect(await screen.findByTestId("e2e-add-device")).toBeTruthy();
    expect(holdsMasterHere).toHaveBeenCalledWith("azzurra");
    expect(screen.queryByTestId("e2e-add-device-hint")).toBeNull();
    view.unmount();

    holdsMasterHere.mockResolvedValue(false);
    renderPane();
    const hint = await screen.findByTestId("e2e-add-device-hint");
    expect(hint.textContent).toBe(
      "Devices are added and revoked from the browser that started this identity.",
    );
    expect(screen.queryByTestId("e2e-add-device")).toBeNull();
  });

  it("shows neither the button nor the hint until there is a key to ask about, then the answer", async () => {
    holdsMasterHere.mockResolvedValue(false);
    setOwn(undefined);
    renderPane();
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(holdsMasterHere).not.toHaveBeenCalled();
    expect(screen.queryByTestId("e2e-add-device-hint")).toBeNull();
    expect(screen.queryByTestId("e2e-add-device")).toBeNull();

    setOwn(OWN);
    expect(await screen.findByTestId("e2e-add-device-hint")).toBeTruthy();
    expect(holdsMasterHere).toHaveBeenCalledWith("azzurra");
  });

  it("add a device opens the panel inline, and closing the panel removes it", async () => {
    renderPane();
    expect(screen.queryByTestId("add-device-panel")).toBeNull();
    fireEvent.click(await screen.findByTestId("e2e-add-device"));
    expect(screen.getByTestId("add-device-panel")).toBeTruthy();
    expect(screen.queryByTestId("e2e-add-device")).toBeNull();

    panel.onClose?.();
    expect(screen.queryByTestId("add-device-panel")).toBeNull();
    expect(panel.unmounted).toBe(1);
    expect(screen.getByTestId("e2e-add-device")).toBeTruthy();
  });

  // issue 2544 (vjt's ruling, point 2): under "your identity", this
  // identity's devices, and a revoke for each but this browser's, behind a
  // confirmation, from the browser that holds the master only.
  const deviceRows = () => screen.getAllByTestId("e2e-own-device");

  it("lists this identity's devices: the id, when it was added, and which one is this browser", async () => {
    renderPane();
    await waitFor(() => expect(deviceRows()).toHaveLength(3));
    expect(ownDevicesHere).toHaveBeenCalledWith("azzurra");
    expect(within("e2e-rail-own").contains(screen.getByTestId("e2e-own-devices"))).toBe(true);
    const [mine, phone, undated] = deviceRows();
    expect(mine?.dataset.did).toBe("8oQnELjX3ZU");
    expect(mine?.dataset.here).toBe("true");
    expect(mine?.textContent).toContain("this browser");
    expect(mine?.textContent).toContain(
      `added ${formatDateTime(Date.parse("2026-11-01T10:00:00Z"))}`,
    );
    expect(phone?.textContent).toContain("AaZaARRDyBk");
    expect(phone?.textContent).not.toContain("this browser");
    expect(phone?.textContent).toContain(
      `added ${formatDateTime(Date.parse("2026-11-03T18:30:00Z"))}`,
    );
    expect(undated?.textContent).not.toContain("added");
  });

  it("the master's browser revokes another device, only once the confirmation says yes, then reads the list again", async () => {
    renderPane();
    await waitFor(() => expect(screen.getAllByTestId("e2e-own-device-revoke")).toHaveLength(2));
    const [mine, phone] = deviceRows();
    expect(mine?.querySelector("[data-testid=e2e-own-device-revoke]")).toBeNull();

    fireEvent.click(phone?.querySelector("[data-testid=e2e-own-device-revoke]") as HTMLElement);
    const asked = confirmRequest();
    expect(asked?.title).toBe("Revoke device");
    expect(asked?.body).toContain("AaZaARRDyBk");
    expect(asked?.defaultButton).toBe("cancel");
    expect(revokeDeviceHere).not.toHaveBeenCalled();
    dismissConfirm();
    expect(revokeDeviceHere).not.toHaveBeenCalled();

    ownDevicesHere.mockClear();
    ownDevicesHere.mockResolvedValue([DEVICES[0], DEVICES[2]]);
    fireEvent.click(phone?.querySelector("[data-testid=e2e-own-device-revoke]") as HTMLElement);
    acceptConfirm();
    expect(revokeDeviceHere).toHaveBeenCalledWith("azzurra", DEVICES[1]?.ed25519);
    await waitFor(() => expect(deviceRows()).toHaveLength(2));
    expect(ownDevicesHere).toHaveBeenCalledTimes(1);
    expect(screen.queryByTestId("e2e-own-devices-error")).toBeNull();
  });

  // issue 2576: an identity holds 3 devices, so the master's browser at the
  // cap is told, beside the revokes, that adding one means revoking one.
  it("tells the master's browser at three devices to revoke one before adding another, and stops once one is revoked", async () => {
    renderPane();
    const full = await screen.findByTestId("e2e-own-devices-full");
    expect(full.textContent).toBe(
      "An identity holds at most 3 devices: revoke one to add another.",
    );
    expect(within("e2e-rail-own").contains(full)).toBe(true);

    ownDevicesHere.mockResolvedValue([DEVICES[0], DEVICES[2]]);
    fireEvent.click(screen.getAllByTestId("e2e-own-device-revoke")[0] as HTMLElement);
    acceptConfirm();
    await waitFor(() => expect(deviceRows()).toHaveLength(2));
    expect(screen.queryByTestId("e2e-own-devices-full")).toBeNull();
  });

  it("gives no revoke advice to another browser at three devices: it cannot revoke", async () => {
    holdsMasterHere.mockResolvedValue(false);
    renderPane();
    await waitFor(() => expect(deviceRows()).toHaveLength(3));
    expect(screen.queryByTestId("e2e-own-devices-full")).toBeNull();
  });

  it("another browser lists the devices read-only, under the hint that says where they are revoked", async () => {
    holdsMasterHere.mockResolvedValue(false);
    renderPane();
    await screen.findByTestId("e2e-add-device-hint");
    await waitFor(() => expect(deviceRows()).toHaveLength(3));
    expect(screen.queryByTestId("e2e-own-device-revoke")).toBeNull();
  });

  it.each([
    ["list-changed", "the device list changed meanwhile"],
    ["unlisted", "it is no longer on the device list"],
    ["failed", "this browser could not sign a new list"],
  ])("a revoke refused as %s says why", async (result, message) => {
    revokeDeviceHere.mockResolvedValue(result);
    renderPane();
    await waitFor(() => expect(screen.getAllByTestId("e2e-own-device-revoke")).toHaveLength(2));
    fireEvent.click(screen.getAllByTestId("e2e-own-device-revoke")[0] as HTMLElement);
    acceptConfirm();
    const error = await screen.findByTestId("e2e-own-devices-error");
    expect(error.textContent).toContain("could not revoke AaZaARRDyBk");
    expect(error.textContent).toContain(message);
  });

  it("a revoke that fails says what failed and logs the cause", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    revokeDeviceHere.mockRejectedValue(new Error("the network is gone"));
    renderPane();
    await waitFor(() => expect(screen.getAllByTestId("e2e-own-device-revoke")).toHaveLength(2));
    fireEvent.click(screen.getAllByTestId("e2e-own-device-revoke")[0] as HTMLElement);
    acceptConfirm();
    expect((await screen.findByTestId("e2e-own-devices-error")).textContent).toBe(
      "could not revoke AaZaARRDyBk: the network is gone",
    );
    expect(warn).toHaveBeenCalled();
    warn.mockRestore();
  });

  it("a list that cannot be read says so", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    ownDevicesHere.mockRejectedValue(new Error("grappa is away"));
    renderPane();
    expect((await screen.findByTestId("e2e-own-devices-error")).textContent).toBe(
      "could not list the devices: grappa is away",
    );
    warn.mockRestore();
  });

  it("reads the list again when the add-device panel closes: a device may have joined", async () => {
    renderPane();
    await waitFor(() => expect(deviceRows()).toHaveLength(3));
    expect(ownDevicesHere).toHaveBeenCalledTimes(1);
    fireEvent.click(await screen.findByTestId("e2e-add-device"));
    panel.onClose?.();
    await waitFor(() => expect(ownDevicesHere).toHaveBeenCalledTimes(2));
  });

  it("a refresh that keeps the key reads neither the list nor the master again; a new key reads both", async () => {
    renderPane();
    await waitFor(() => expect(deviceRows()).toHaveLength(3));
    const phone = deviceRows()[1];
    expect(ownDevicesHere).toHaveBeenCalledTimes(1);
    expect(holdsMasterHere).toHaveBeenCalledTimes(1);

    setOwn(OWN);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(ownDevicesHere).toHaveBeenCalledTimes(1);
    expect(holdsMasterHere).toHaveBeenCalledTimes(1);
    // The rows stay the same nodes: a focused revoke keeps its focus.
    expect(deviceRows()[1]).toBe(phone);

    setOwn(KEY);
    await waitFor(() => expect(ownDevicesHere).toHaveBeenCalledTimes(2));
    expect(holdsMasterHere).toHaveBeenCalledTimes(2);
  });

  it("a revoke's refusal stays through the read that follows it, and goes with the next read", async () => {
    revokeDeviceHere.mockResolvedValue("list-changed");
    renderPane();
    await waitFor(() => expect(screen.getAllByTestId("e2e-own-device-revoke")).toHaveLength(2));
    fireEvent.click(screen.getAllByTestId("e2e-own-device-revoke")[0] as HTMLElement);
    acceptConfirm();
    await screen.findByTestId("e2e-own-devices-error");
    expect(ownDevicesHere).toHaveBeenCalledTimes(2);

    fireEvent.click(await screen.findByTestId("e2e-add-device"));
    panel.onClose?.();
    await waitFor(() => expect(ownDevicesHere).toHaveBeenCalledTimes(3));
    await waitFor(() => expect(screen.queryByTestId("e2e-own-devices-error")).toBeNull());
  });

  it("asks for no list while there is no key, nor while the identity is elsewhere", async () => {
    setOwn(undefined);
    renderPane();
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(ownDevicesHere).not.toHaveBeenCalled();
    expect(screen.queryByTestId("e2e-own-devices")).toBeNull();
    setElsewhere("no-keys");
    setOwn(OWN);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(screen.queryByTestId("e2e-own-devices")).toBeNull();
  });

  it("says why a copy failed", async () => {
    copyText.mockRejectedValue(new Error("copy it by hand"));
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-own-identity-copy"));
    expect(await screen.findByText("copy it by hand")).toBeTruthy();
  });

  // issue 2544 (vjt's ruling): the key shown is verified with a button, for
  // when the user compared it with the peer out of band; nothing pastes one.
  it("verifies the key shown with the button beside it, and the button goes once it is verified", async () => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    setRows([{ kind: "accepted", id: "a", at, nick: "Bob", ed25519: KEY }]);
    renderPane();
    const verify = screen.getByTestId("e2e-peer-verify");
    expect(within("e2e-rail-peer").contains(verify)).toBe(true);
    expect(verify.textContent).toBe("verify");
    fireEvent.click(verify);
    expect(pinEncryptedKey).toHaveBeenCalledWith("azzurra", "bob", KEY, true);
    await waitFor(() => expect((verify as HTMLButtonElement).disabled).toBe(false));
    expect(screen.queryByTestId("e2e-peer-verify-error")).toBeNull();

    setTrust({ master: KEY, verified: true, devices: 1 });
    expect(screen.queryByTestId("e2e-peer-verify")).toBeNull();
  });

  it("offers no verify with no key yet, while a comparison runs, or with the identity elsewhere", () => {
    renderPane();
    expect(screen.queryByTestId("e2e-peer-verify")).toBeNull();
    setTrust({ master: KEY, verified: false, devices: 1 });
    expect(screen.getByTestId("e2e-peer-verify")).toBeTruthy();
    // The badge's door is shut while one runs; the rail's is too.
    setSas({ role: "a", phase: "started", confirmed: false, here: true, emoji: null });
    expect(screen.queryByTestId("e2e-peer-verify")).toBeNull();
    setSas(null);
    expect(screen.getByTestId("e2e-peer-verify")).toBeTruthy();
    setElsewhere("no-keys");
    expect(screen.queryByTestId("e2e-peer-verify")).toBeNull();
  });

  it("holds no form to paste a key", () => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    expect(within("e2e-rail").querySelector("input, form")).toBeNull();
  });

  it("a verify that fails says what failed and logs the cause", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    pinEncryptedKey.mockRejectedValue(new Error("the network is gone"));
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-peer-verify"));

    expect((await screen.findByTestId("e2e-peer-verify-error")).textContent).toBe(
      "could not verify the key: the network is gone",
    );
    expect(warn).toHaveBeenCalled();
    warn.mockRestore();
  });

  it.each([
    ["bad-key", "that is not an Ed25519 key"],
    ["own-key", "that is your own key"],
  ])("a refused verify (%s) says why", async (result, message) => {
    pinEncryptedKey.mockResolvedValue(result);
    setTrust({ master: KEY, verified: false, devices: 1 });
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-peer-verify"));
    expect((await screen.findByTestId("e2e-peer-verify-error")).textContent).toContain(message);
  });
});

describe("EncryptedChatPane, compose and the chat's tools", () => {
  // issue 2512 — the compose box every window has: a text area that wraps a
  // long line instead of scrolling it sideways, Enter sends, and what went is
  // in the window's history for the up arrow.
  it("sends what was typed through the encrypted door, and keeps it in the window's history", async () => {
    renderPane();
    const input = composer();
    expect(input.tagName).toBe("TEXTAREA");
    type("segreto");
    enter();

    await waitFor(() => expect(sendEncrypted).toHaveBeenCalledWith("azzurra", "bob", "segreto"));
    expect(input.value).toBe("");
    fireEvent.keyDown(input, { key: "ArrowUp" });
    expect(input.value).toBe("segreto");
  });

  it("sends nothing blank", async () => {
    renderPane();
    type("   ");
    enter();
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(sendEncrypted).not.toHaveBeenCalled();
  });

  // issues 2513 + 2536 — the ciphertext view changes what the lines show, not
  // what the compose box does: `/me` still goes to the peer encrypted as an
  // ACTION, and any other command still runs instead of reaching the peer.
  it("in the ciphertext view the compose box still sends /me encrypted and keeps a command from the peer", async () => {
    setWireView("azzurra/bob");
    renderPane();
    type("/me waves");
    enter();
    await waitFor(() =>
      expect(sendEncrypted).toHaveBeenCalledWith("azzurra", "bob", wireBody("waves", true)),
    );

    sendEncrypted.mockClear();
    type("/whois bob");
    enter();
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(sendEncrypted).not.toHaveBeenCalled();
  });

  it("the magnifier opens a search over the messages, any case, counted; Esc closes it and shows all", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "Ciao, the CODES are ready" },
      { kind: "out", id: "2", at, body: "which codes?", state: "sent", reason: null },
      { kind: "pinned", id: "3", at, nick: "Bob", ed25519: KEY },
      { kind: "in", id: "4", at, nick: "Bob", ed25519: KEY, body: "never mind" },
      { kind: "undecryptable", id: "5", at, nick: "Bob" },
    ]);
    renderPane();
    const shown = () => lines().map(line);
    expect(screen.queryByTestId("e2e-search-input")).toBeNull();

    const toggle = screen.getByTestId("e2e-search-toggle");
    fireEvent.click(toggle);
    expect(toggle.getAttribute("aria-pressed")).toBe("true");
    const input = screen.getByTestId("e2e-search-input") as HTMLInputElement;
    expect(screen.queryByTestId("e2e-search-count")).toBeNull();

    fireEvent.input(input, { target: { value: " codes " } });
    expect(shown()).toEqual(["privmsg <Bob>", "privmsg <alice>"]);
    expect(screen.getByTestId("e2e-search-count").textContent).toBe("2 of 3 messages");

    fireEvent.input(input, { target: { value: "nothing like it" } });
    expect(lines()).toEqual([]);
    expect(screen.getByTestId("e2e-search-count").textContent).toBe("0 of 3 messages");

    fireEvent.keyDown(input, { key: "Escape" });
    expect(screen.queryByTestId("e2e-search-input")).toBeNull();
    expect(shown()).toEqual([
      "privmsg <Bob>",
      "privmsg <alice>",
      "privmsg <Bob>",
      "server_event Bob",
    ]);

    // Opened again, it starts empty.
    fireEvent.click(toggle);
    expect((screen.getByTestId("e2e-search-input") as HTMLInputElement).value).toBe("");
  });

  // issue 2536 — the search reads what a line says: an ACTION's envelope is
  // framing, not text.
  it("the search finds an ACTION by its words, never by its envelope", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([
      { kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "\x01ACTION waves\x01" },
      { kind: "in", id: "2", at, nick: "Bob", ed25519: KEY, body: "ciao" },
    ]);
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-search-toggle"));
    const input = screen.getByTestId("e2e-search-input") as HTMLInputElement;

    fireEvent.input(input, { target: { value: "action" } });
    expect(lines()).toEqual([]);
    fireEvent.input(input, { target: { value: "waves" } });
    expect(lines().map((row) => row.dataset.kind)).toEqual(["action"]);
  });

  it("the shredder asks first, and deletes the chat only on the dialog's yes", () => {
    renderPane();
    const shredder = screen.getByTestId("e2e-delete-chat");
    expect(shredder.getAttribute("aria-label")).toBe("delete the chat with Bob");

    fireEvent.click(shredder);
    const asked = confirmRequest();
    expect(asked?.title).toBe("Delete encrypted chat");
    expect(asked?.body).toContain("Delete the messages with Bob on this device?");
    expect(asked?.defaultButton).toBe("cancel");
    expect(deleteEncryptedChat).not.toHaveBeenCalled();

    acceptConfirm();
    expect(deleteEncryptedChat).toHaveBeenCalledWith("azzurra", "bob");
  });

  it("hosts the rail's door and the window list's at the ends of the bar", () => {
    render(() => (
      <EncryptedChatPane
        networkSlug="azzurra"
        nick="bob"
        ownNick="alice"
        windowsOpener={<button type="button" data-testid="windows-door" />}
        railOpener={<button type="button" data-testid="rail-door" />}
        onDialogOpen={null}
      />
    ));
    const bar = screen.getByTestId("e2e-pane").querySelector(".e2e-header-main") as HTMLElement;
    expect(bar.firstElementChild?.getAttribute("data-testid")).toBe("windows-door");
    expect(bar.lastElementChild?.getAttribute("data-testid")).toBe("rail-door");
  });

  // Mobile: the rail is a drawer over the pane, and a dialog opens behind it
  // when the peer asks while it is up.
  it("says each time a dialog over the body opens: the emoji comparison's, the badge's key", () => {
    const opened = vi.fn();
    render(() => (
      <EncryptedChatPane
        networkSlug="azzurra"
        nick="bob"
        ownNick="alice"
        windowsOpener={null}
        railOpener={null}
        onDialogOpen={opened}
      />
    ));
    expect(opened).not.toHaveBeenCalled();

    setSas({ role: "b", phase: "asked", confirmed: false, here: false, emoji: null });
    expect(opened).toHaveBeenCalledTimes(1);
    // A step of the same comparison is no new dialog.
    setSas({ role: "b", phase: "accepted", confirmed: false, here: true, emoji: null });
    expect(opened).toHaveBeenCalledTimes(1);

    setSas(null);
    setSas({ role: "a", phase: "started", confirmed: false, here: true, emoji: null });
    expect(opened).toHaveBeenCalledTimes(2);

    setSas(null);
    setTrust({ master: KEY, verified: false, devices: 1 });
    fireEvent.click(screen.getByTestId("e2e-peer-trust").closest("button") as HTMLButtonElement);
    expect(screen.getByTestId("e2e-key-dialog")).toBeTruthy();
    expect(opened).toHaveBeenCalledTimes(3);
  });
});

// The account's identity for the network is held elsewhere (another device,
// or a wiped browser): never replaced silently. A card in the chat says so
// (vjt's ruling 4) and, since issue 2547, says WHY and what grappa holds,
// then leads to pairing this browser; a new identity stays behind a
// disclosure and a confirmation that names what it destroys. Nothing can be
// sent meanwhile, and the rail can act on nothing.
describe("EncryptedChatPane, an identity held elsewhere", () => {
  it("says why, offers pairing first and a new identity only behind a disclosure, and keeps compose shut", () => {
    setTrust({ master: KEY, verified: false, devices: 1 });
    setElsewhere("no-keys");
    renderPane();

    const why = screen.getByTestId("e2e-identity-elsewhere");
    expect(why.dataset.reason).toBe("no-keys");
    expect(why.textContent).toContain("this browser holds no keys");
    expect(within("e2e-step").dataset.step).toBe("elsewhere");
    expect(screen.getByTestId("e2e-rail-elsewhere")).toBeTruthy();
    // Issue 2549: pairing starts on the device that holds the identity and is
    // accepted here from the banner; there is no link to paste.
    const how = screen.getByTestId("e2e-identity-pair-how");
    expect(how.textContent).toContain("pair this browser with a device that holds it");
    expect(how.textContent).toContain('"add a device"');
    expect(how.textContent).toContain('"Pair this browser"');
    expect(within("e2e-step").querySelector("input")).toBeNull();
    // The new identity sits in a disclosure that starts closed, after the
    // pairing guidance: the other way, not the first one.
    const replace = screen.getByTestId("e2e-identity-replace");
    const other = replace.closest("details");
    expect(other).not.toBeNull();
    expect(other?.open).toBe(false);
    expect(within("e2e-step").contains(other)).toBe(true);
    expect(other?.querySelector("summary")).toBe(screen.getByTestId("e2e-identity-other-way"));
    expect(screen.getByTestId("e2e-identity-other-way").textContent).toBe(
      "none of your devices can pair this browser",
    );
    expect(how.compareDocumentPosition(other as Node) & Node.DOCUMENT_POSITION_FOLLOWING).toBe(
      Node.DOCUMENT_POSITION_FOLLOWING,
    );
    expect(replace.textContent).toBe("start a new identity here");
    // Nothing that needs the identity: no key to copy or verify, no SAS.
    expect(screen.queryByTestId("e2e-own-identity")).toBeNull();
    expect(screen.queryByTestId("e2e-peer-verify")).toBeNull();
    expect(screen.getByTestId("e2e-peer-trust").closest("button")).toBeNull();
    expect(composeShut()).toBe(true);
  });

  it("says, for each reason the sync found, its own why", () => {
    const anchors: Record<ElsewhereReason, string> = {
      "no-keys": "this browser holds no keys",
      replaced: "was replaced on another device",
      "left-out": "no longer one of the devices",
      "no-list": "no longer holds the list",
    };
    for (const reason of Object.keys(anchors) as ElsewhereReason[]) {
      setElsewhere(reason);
      const { unmount } = renderPane();
      const why = screen.getByTestId("e2e-identity-elsewhere");

      expect(why.dataset.reason).toBe(reason);
      expect(why.textContent).toBe(ELSEWHERE_WHY[reason]);
      expect(why.textContent).toContain(anchors[reason]);
      unmount();
    }
    expect(new Set(Object.values(ELSEWHERE_WHY)).size).toBe(4);
  });

  it("says how many devices grappa lists for the identity, and when one was last active", async () => {
    // 4h 12m and a few seconds ago: the line reads the same for a minute.
    const lastActive = new Date(Date.now() - (4 * 3600 + 12 * 60 + 5) * 1000).toISOString();
    identityDevices.mockResolvedValue({ listed: 2, lastActive });
    setElsewhere("no-keys");
    renderPane();

    expect((await screen.findByTestId("e2e-identity-devices")).textContent).toBe(
      "grappa lists 2 of your devices, one active 4h 12m ago",
    );
    expect(identityDevices).toHaveBeenCalledWith("azzurra");
  });

  it("a devices read grappa refused is logged and leaves the line out, the rest of the card stays", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    const refused = new ApiError(503, "unavailable");
    identityDevices.mockRejectedValue(refused);
    setElsewhere("no-keys");
    renderPane();

    await vi.waitFor(() =>
      expect(warn).toHaveBeenCalledWith(
        "[e2e] could not read the devices grappa holds on azzurra",
        refused,
      ),
    );
    expect(screen.queryByTestId("e2e-identity-devices")).toBeNull();
    expect(screen.getByTestId("e2e-identity-pair-how")).toBeTruthy();
    expect(screen.getByTestId("e2e-identity-replace")).toBeTruthy();
    warn.mockRestore();
  });

  it("shuts the compose box on what was typed before, and opens it again once the network reads ready", () => {
    renderPane();
    type("typed");
    expect(composeShut()).toBe(false);
    setElsewhere("no-keys");

    expect(composeShut()).toBe(true);
    expect(composer().value).toBe("typed");
    setElsewhere(null);
    expect(composeShut()).toBe(false);
  });

  it("offers no control that needs the identity: the alarm's key cannot be taken, the chat cannot be deleted", () => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows([{ kind: "key_alarm", id: "a", at, nick: "Bob", presented: OWN }]);
    setElsewhere("no-keys");
    renderPane();
    const remove = screen.getByTestId("e2e-delete-chat") as HTMLButtonElement;

    expect(screen.queryByTestId("e2e-alarm-accept")).toBeNull();
    expect(screen.queryByTestId("e2e-rail-alarm-accept")).toBeNull();
    expect(remove.disabled).toBe(true);
    fireEvent.click(remove);
    expect(confirmRequest()).toBeNull();
    expect(deleteEncryptedChat).not.toHaveBeenCalled();

    // Once the network reads ready again, they come back.
    setElsewhere(null);
    expect(screen.getByTestId("e2e-alarm-accept")).toBeTruthy();
    expect(screen.getByTestId("e2e-rail-alarm-accept")).toBeTruthy();
    expect(remove.disabled).toBe(false);
  });

  it("a new identity takes two taps, the second naming what it destroys", () => {
    setElsewhere("no-keys");
    renderPane();
    const button = screen.getByTestId("e2e-identity-replace");

    fireEvent.click(button);

    expect(replaceEncryptedIdentity).not.toHaveBeenCalled();
    const confirm = button.textContent ?? "";
    expect(confirm).toContain("every other device of this account loses this identity");
    expect(confirm).toContain("every contact sees a key alarm and must verify it again");
    expect(confirm).toContain("nothing encrypted to the old identity can be read here");
  });

  it("confirmed, starts the new identity, and once the network reads ready, compose opens", async () => {
    replaceEncryptedIdentity.mockImplementation(async () => {
      setElsewhere(null);
    });
    setElsewhere("no-keys");
    renderPane();
    const button = screen.getByTestId("e2e-identity-replace");

    fireEvent.click(button);
    fireEvent.click(button);

    expect(replaceEncryptedIdentity).toHaveBeenCalledWith("azzurra");
    await vi.waitFor(() => expect(composeShut()).toBe(false));
    expect(screen.queryByTestId("e2e-identity-elsewhere")).toBeNull();
    expect(screen.getByTestId("e2e-own-identity").textContent).toBe(OWN);
  });

  it("a new identity cannot be asked for twice while one is being made", async () => {
    let done: () => void = () => undefined;
    replaceEncryptedIdentity.mockImplementation(
      () =>
        new Promise<void>((resolve) => {
          done = resolve;
        }),
    );
    setElsewhere("no-keys");
    renderPane();
    const button = screen.getByTestId("e2e-identity-replace") as HTMLButtonElement;

    fireEvent.click(button);
    fireEvent.click(button);
    expect(button.disabled).toBe(true);
    fireEvent.click(button);
    fireEvent.click(button);

    expect(replaceEncryptedIdentity).toHaveBeenCalledTimes(1);
    done();
    await vi.waitFor(() => expect(button.disabled).toBe(false));
  });

  it("a new identity grappa refused says why, logs the cause, and is still offered", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    const refused = new ApiError(503, "unavailable");
    replaceEncryptedIdentity.mockRejectedValue(refused);
    setElsewhere("no-keys");
    renderPane();
    const button = screen.getByTestId("e2e-identity-replace");

    fireEvent.click(button);
    fireEvent.click(button);

    expect((await screen.findByTestId("e2e-identity-replace-error")).textContent).toBe(
      friendlyApiError(refused),
    );
    expect(warn).toHaveBeenCalledWith("[e2e] could not start a new identity on azzurra", refused);
    expect(button.textContent).toBe("start a new identity here");
    expect(composeShut()).toBe(true);
    warn.mockRestore();
  });

  it("a new identity that failed on this device says what failed, not that the server is away", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    const broken = new Error("the database is closing");
    replaceEncryptedIdentity.mockRejectedValue(broken);
    setElsewhere("no-keys");
    renderPane();
    const button = screen.getByTestId("e2e-identity-replace");

    fireEvent.click(button);
    fireEvent.click(button);

    expect((await screen.findByTestId("e2e-identity-replace-error")).textContent).toBe(
      "could not start a new identity: the database is closing",
    );
    expect(warn).toHaveBeenCalledWith("[e2e] could not start a new identity on azzurra", broken);
    warn.mockRestore();
  });
});

// issue 2547 — the card's line on what grappa holds: the count of devices its
// list names, and how long ago one of them read its inbox.
describe("heldDevicesLine", () => {
  const now = Date.parse("2026-11-05T04:42:30Z");
  const ago = (seconds: number) => new Date(now - seconds * 1000).toISOString();

  it("says grappa lists none of the devices when its list names none", () => {
    expect(heldDevicesLine({ listed: 0, lastActive: null }, now)).toBe(
      "grappa lists none of your devices",
    );
  });

  it("names the one device's activity, or only the count when none is known", () => {
    expect(heldDevicesLine({ listed: 1, lastActive: ago(45) }, now)).toBe(
      "grappa lists 1 of your devices, active 45s ago",
    );
    expect(heldDevicesLine({ listed: 1, lastActive: null }, now)).toBe(
      "grappa lists 1 of your devices",
    );
  });

  it("says one of several was active, or only the count when none is known", () => {
    expect(heldDevicesLine({ listed: 3, lastActive: ago(4 * 3600 + 12 * 60) }, now)).toBe(
      "grappa lists 3 of your devices, one active 4h 12m ago",
    );
    expect(heldDevicesLine({ listed: 2, lastActive: null }, now)).toBe(
      "grappa lists 2 of your devices",
    );
  });

  it("drops an activity it cannot read rather than guess one", () => {
    expect(heldDevicesLine({ listed: 2, lastActive: "not a time" }, now)).toBe(
      "grappa lists 2 of your devices",
    );
  });
});

// issue 2577 — a peer's message grappa announced at its first line: the window
// hands the scrollback its own chat's arrivals, which the pane draws after the
// lines, and follows the store as each one lands or is lost.
describe("EncryptedChatPane — messages on their way (issue 2577)", () => {
  const arrivingRows = () =>
    Array.from(
      within("e2e-pane").querySelectorAll<HTMLElement>("[data-testid=scrollback-arriving]"),
    );

  it("draws this chat's arrivals after its lines, none of another chat's, until the store lets them go", () => {
    setRows([{ kind: "in", id: "1", at, nick: "Bob", ed25519: KEY, body: "ciao" }]);
    setArrivals({
      "azzurra/bob": [
        { nick: "Bob", fromDid: "AaZaARRDyBk", msgid: "q83vEjRWeJA", at: at + 5_000 },
        { nick: "Bob", fromDid: "AaZaARRDyBk", msgid: "r94wFkSXfKB", at: at + 6_000 },
      ],
      "azzurra/carol": [{ nick: "carol", fromDid: "AbZbARRDyBk", msgid: "s05xGlTYgLC", at }],
      "libera/bob": [{ nick: "bob", fromDid: "AbZbARRDyBk", msgid: "t16yHmUZhMD", at }],
    });
    renderPane();

    const shown = arrivingRows();
    expect(shown.map((row) => row.dataset.nick)).toEqual(["Bob", "Bob"]);
    expect(shown.map((row) => row.querySelector(".scrollback-time")?.textContent)).toEqual([
      formatTime(at + 5_000),
      formatTime(at + 6_000),
    ]);
    const last = lines().at(-1);
    expect(body(last)).toBe("ciao");
    expect(
      (last?.compareDocumentPosition(shown[0] as Node) ?? 0) & Node.DOCUMENT_POSITION_FOLLOWING,
    ).not.toBe(0);

    // The first lands (the store hides it), the second is lost: both go.
    setArrivals({
      "azzurra/bob": [
        { nick: "Bob", fromDid: "AaZaARRDyBk", msgid: "r94wFkSXfKB", at: at + 6_000 },
      ],
    });
    expect(arrivingRows()).toHaveLength(1);
    setArrivals({});
    expect(arrivingRows()).toHaveLength(0);
  });
});

// issue 2610 — switching the chat between its plaintext and its ciphertext
// (issue 2513) re-renders every line in place, and a payload is longer than
// the words it carries, so every line changes height at once: a scroll offset
// kept in pixels then shows other lines. The reader's place is held in LINES:
// at the bottom stays at the bottom (and follows); anywhere else the line at
// the top of the view stays there, cut off by as much as it was.
describe("EncryptedChatPane, issue 2610 — the ciphertext view keeps the reader's place", () => {
  const PLAIN_PX = 20;
  const CIPHER_PX = 60;
  const VIEWPORT_PX = 100;

  // What is under test is where the pane puts the reader when the lines change
  // height, so jsdom gets a screen: lines stacked from 0, 20px tall in the
  // plaintext and 60px in the ciphertext view, in a 100px viewport whose
  // `scrollTop` clamps as a browser's does, also when the content under it
  // shrinks. Every height is read off the line's CURRENT body, so a reading
  // taken after the lines were replaced measures the new heights, and a cure
  // that looked at the screen too late would say so.
  const stageScreen = () => {
    let stored = 0;
    const height = (line: Element) =>
      line.querySelector(".scrollback-body")?.textContent?.startsWith("E2E ")
        ? CIPHER_PX
        : PLAIN_PX;
    const linesOf = (list: Element | null) =>
      Array.from(list?.querySelectorAll(".scrollback-line") ?? []);
    const extent = (list: Element) => linesOf(list).reduce((sum, l) => sum + height(l), 0);
    const maxTop = (list: Element) => Math.max(0, extent(list) - VIEWPORT_PX);
    const top = (line: Element) => {
      let y = 0;
      for (const l of linesOf(line.closest("[data-testid=scrollback]"))) {
        if (l === line) return y;
        y += height(l);
      }
      return y;
    };
    const isLine = (el: Element) => el.classList.contains("scrollback-line");
    // The same screen through `getBoundingClientRect`, the list's box at 0.
    const nativeRect = Element.prototype.getBoundingClientRect;
    Element.prototype.getBoundingClientRect = function (this: Element) {
      const list = this.closest("[data-testid=scrollback]");
      if (list === null || !(isLine(this) || isList(this))) return nativeRect.call(this);
      const y = isList(this) ? 0 : top(this) - Math.min(stored, maxTop(list));
      const h = isList(this) ? VIEWPORT_PX : height(this);
      return { x: 0, y, top: y, bottom: y + h, left: 0, right: 0, width: 0, height: h } as DOMRect;
    };
    const restores = [
      () => {
        Element.prototype.getBoundingClientRect = nativeRect;
      },
      stage("offsetTop", (el) => (isLine(el) ? top(el) : undefined), null),
      stage("offsetHeight", (el) => (isLine(el) ? height(el) : undefined), null),
      stage("clientHeight", (el) => (isList(el) ? VIEWPORT_PX : undefined), null),
      stage(
        "scrollHeight",
        (el) => (isList(el) ? Math.max(extent(el), VIEWPORT_PX) : undefined),
        null,
      ),
      stage(
        "scrollTop",
        (el) => (isList(el) ? Math.min(stored, maxTop(el)) : undefined),
        (el, value) => {
          stored = Math.max(0, Math.min(value, maxTop(el)));
        },
      ),
    ];
    return () => {
      for (const restore of restores) restore();
    };
  };

  // Twelve of Bob's messages, each with the payload it crossed IRC as.
  const chatOf = (n: number): ChatRow[] =>
    Array.from({ length: n }, (_, i) => ({
      kind: "in" as const,
      id: `m${i + 1}`,
      at: at + i,
      nick: "Bob",
      ed25519: KEY,
      body: `riga ${i + 1}`,
      wire: [
        {
          verb: "msg" as const,
          msgid: `${String(i + 1).padStart(11, "x")}`,
          payload: `{"ck":"${i}","bodies":{"d":"e"}}`,
        },
      ],
    }));

  const scrollback = () =>
    within("e2e-pane").querySelector("[data-testid=scrollback]") as HTMLElement;
  // The line at the top of the view, by its number in the window, and how far
  // its top sits from the top of the view (negative: cut off above). A pixel
  // or less of a line is a sliver, not a line in view.
  const firstInView = () => {
    const list = scrollback();
    const line = lines().find((l) => l.offsetTop + l.offsetHeight > list.scrollTop + 1);
    return line === undefined
      ? null
      : { id: line.dataset.msgId, offset: line.offsetTop - list.scrollTop };
  };
  // How far the view sits above the last line: 0 at the bottom. Raw pixels,
  // never the pane's 50px "following" band, which would hide a short miss.
  const belowTail = () => {
    const list = scrollback();
    return list.scrollHeight - list.scrollTop - list.clientHeight;
  };
  const frames = (n: number) =>
    new Promise<void>((resolve) => {
      const step = (left: number) =>
        left === 0 ? resolve() : requestAnimationFrame(() => step(left - 1));
      step(n);
    });

  // The pane opens at the bottom; the reader takes it up to `top`, as a
  // finger or a wheel does (the input the pane reads as the reader's own).
  const scrollUpTo = async (top: number) => {
    const list = scrollback();
    await waitFor(() => expect(belowTail()).toBe(0));
    list.dispatchEvent(new Event("pointerdown", { bubbles: true }));
    list.dispatchEvent(new Event("scroll"));
    list.scrollTop = top;
    list.dispatchEvent(new Event("scroll"));
    expect(list.dataset.follow).toBe("off");
  };

  const open = (n: number) => {
    setTrust({ master: KEY, verified: true, devices: 1 });
    setRows(chatOf(n));
    renderPane();
  };

  it("a reader in the middle keeps the line at the top of the view where it was, into the ciphertext and back", async () => {
    const restore = stageScreen();
    try {
      open(12);
      await scrollUpTo(70);
      // Line 4 at the top, its first 10px above the view.
      expect(firstInView()).toEqual({ id: "4", offset: -10 });

      setWireView("azzurra/bob");
      // The premise: the lines did grow, so 70px now shows other lines.
      expect(lines()[3]?.offsetHeight).toBe(CIPHER_PX);
      expect(firstInView()).toEqual({ id: "4", offset: -10 });
      // And nothing moves it afterwards.
      await frames(4);
      expect(firstInView()).toEqual({ id: "4", offset: -10 });

      setWireView(null);
      expect(lines()[3]?.offsetHeight).toBe(PLAIN_PX);
      expect(firstInView()).toEqual({ id: "4", offset: -10 });
      await frames(4);
      expect(firstInView()).toEqual({ id: "4", offset: -10 });
      // Still the reader's own place: the pane does not start following.
      expect(scrollback().dataset.follow).toBe("off");
    } finally {
      restore();
    }
  });

  it("a top line cut off by more than its plaintext height shows from its top when the plaintext comes back", async () => {
    const restore = stageScreen();
    try {
      open(12);
      setWireView("azzurra/bob");
      // Line 4 runs 180–240 in the ciphertext: 50px of it above the view.
      await scrollUpTo(230);
      expect(firstInView()).toEqual({ id: "4", offset: -50 });

      setWireView(null);
      // 20px tall again, so "50px above" would put all of it out of sight.
      expect(firstInView()).toEqual({ id: "4", offset: 0 });
    } finally {
      restore();
    }
  });

  // An offset is whole pixels and a scroll position need not be: the line
  // above the reader's can stick out by a fraction, and anchoring on it would
  // grow it into the view and push the reader's line down.
  it("a sliver of the line above is not the reader's line", async () => {
    const restore = stageScreen();
    try {
      open(12);
      // Line 4 runs 60–80: half a pixel of it shows above line 5.
      await scrollUpTo(79.5);
      expect(firstInView()).toEqual({ id: "5", offset: 0.5 });

      setWireView("azzurra/bob");
      expect(firstInView()).toEqual({ id: "5", offset: 0.5 });
    } finally {
      restore();
    }
  });

  // A re-render that writes nothing fires no scroll event, so nothing else
  // would see the bottom come within reach: line 1 stays where it was, and the
  // plaintext under it ends 10px below the view.
  it("a re-render that brings the bottom within reach without a write follows from there", async () => {
    const restore = stageScreen();
    try {
      open(6);
      setWireView("azzurra/bob");
      await scrollUpTo(10);
      expect(firstInView()).toEqual({ id: "1", offset: -10 });

      setWireView(null);
      expect(firstInView()).toEqual({ id: "1", offset: -10 });
      expect(belowTail()).toBe(10);
      expect(scrollback().dataset.follow).toBe("on");
    } finally {
      restore();
    }
  });

  it("a reader at the bottom stays at the bottom, into the ciphertext and back, and goes on following", async () => {
    const restore = stageScreen();
    try {
      open(12);
      await waitFor(() => expect(belowTail()).toBe(0));

      setWireView("azzurra/bob");
      await waitFor(() => expect(belowTail()).toBe(0));
      expect(scrollback().dataset.follow).toBe("on");
      setRows(chatOf(13));
      await waitFor(() => expect(lines()).toHaveLength(13));
      await waitFor(() => expect(belowTail()).toBe(0));

      setWireView(null);
      await waitFor(() => expect(belowTail()).toBe(0));
      expect(scrollback().dataset.follow).toBe("on");
    } finally {
      restore();
    }
  });

  // issue 2583 — the rail's `ciphertext` entry flips the view in place and its
  // menu stays open around it, holding the overlay lock (`createOverlayLock`
  // in RailActions) that freezes the pane at the pixels it was at when the
  // menu opened. Those pixels are no position once the lines change height.
  describe("from the rail's menu, which holds the overlay lock while it is open", () => {
    let held = 0;
    const holdLock = async () => {
      pushOverlay(null);
      held += 1;
      // The menu has been open a while when its entry is tapped.
      await frames(3);
    };
    const releaseLock = async () => {
      popOverlay(null);
      held -= 1;
      // The lock's close edge restores across two frames.
      await frames(4);
    };

    it("a reader in the middle keeps the top line under the menu and once it closes, both ways", async () => {
      const restore = stageScreen();
      try {
        open(12);
        await scrollUpTo(70);
        expect(firstInView()).toEqual({ id: "4", offset: -10 });

        await holdLock();
        expect(overlayCount()).toBe(1);
        setWireView("azzurra/bob");
        expect(firstInView()).toEqual({ id: "4", offset: -10 });
        await releaseLock();
        expect(firstInView()).toEqual({ id: "4", offset: -10 });

        await holdLock();
        setWireView(null);
        expect(firstInView()).toEqual({ id: "4", offset: -10 });
        await releaseLock();
        expect(firstInView()).toEqual({ id: "4", offset: -10 });
      } finally {
        for (; held > 0; held -= 1) popOverlay(null);
        restore();
      }
    });

    // #1121 — lines that arrive under the lock leave a reader who was at the
    // bottom above it and still following. The flip's own write, and the scroll
    // event a browser fires for it (dispatched here: jsdom fires none), must
    // not read as that reader scrolling up.
    it("a reader the lock left above new lines, still following, is still following after the flips", async () => {
      const restore = stageScreen();
      try {
        open(12);
        await waitFor(() => expect(belowTail()).toBe(0));
        await holdLock();
        setRows(chatOf(16));
        await waitFor(() => expect(lines()).toHaveLength(16));
        await releaseLock();
        // The premise: 80px above the bottom, following.
        expect(belowTail()).toBe(80);
        expect(scrollback().dataset.follow).toBe("on");

        for (const view of ["azzurra/bob", null]) {
          setWireView(view);
          scrollback().dispatchEvent(new Event("scroll"));
          expect(firstInView()).toEqual({ id: "8", offset: 0 });
          expect(scrollback().dataset.follow).toBe("on");
        }
      } finally {
        for (; held > 0; held -= 1) popOverlay(null);
        restore();
      }
    });

    it("a reader at the bottom stays at the bottom under the menu and once it closes, both ways", async () => {
      const restore = stageScreen();
      try {
        open(12);
        await waitFor(() => expect(belowTail()).toBe(0));

        await holdLock();
        setWireView("azzurra/bob");
        expect(belowTail()).toBe(0);
        await releaseLock();
        expect(belowTail()).toBe(0);
        expect(scrollback().dataset.follow).toBe("on");

        await holdLock();
        setWireView(null);
        expect(belowTail()).toBe(0);
        await releaseLock();
        expect(belowTail()).toBe(0);
        expect(scrollback().dataset.follow).toBe("on");
      } finally {
        for (; held > 0; held -= 1) popOverlay(null);
        restore();
      }
    });

    // Review F1 — a re-anchor under the lock moves `scrollTop` while `onScroll`
    // is held off, and nothing then told `onScroll` where the reader now is: its
    // baseline stayed at the tail write before the lock (the scroll event a
    // browser fires for it, dispatched here: jsdom fires none), in the old
    // layout and far below the line the plaintext puts the reader on. Their
    // next small scroll DOWN then read as a scroll up and turned off the follow.
    it("a reader the lock left above new lines and re-anchored lower under it scrolls down and still follows", async () => {
      const restore = stageScreen();
      try {
        open(12);
        setWireView("azzurra/bob");
        await waitFor(() => expect(belowTail()).toBe(0));
        scrollback().dispatchEvent(new Event("scroll"));
        await holdLock();
        setRows(chatOf(24));
        await waitFor(() => expect(lines()).toHaveLength(24));
        setWireView(null);
        await releaseLock();
        // The premise: line 11 at the top of the view, well above the bottom,
        // still following (#1121).
        expect(firstInView()).toEqual({ id: "11", offset: 0 });
        expect(belowTail()).toBe(180);
        expect(scrollback().dataset.follow).toBe("on");

        const list = scrollback();
        list.dispatchEvent(new Event("pointerdown", { bubbles: true }));
        list.scrollTop += 5;
        list.dispatchEvent(new Event("scroll"));
        expect(belowTail()).toBe(175);
        expect(list.dataset.follow).toBe("on");
      } finally {
        for (; held > 0; held -= 1) popOverlay(null);
        restore();
      }
    });

    // Review F3, the orchestrator's call (least surprise): the same screen and
    // the same gesture end in the same follow state whichever door the flip came
    // through. Without a lock, a flip that brings the bottom within reach
    // follows from there (above); under the lock, its close edge does the same.
    it("a re-render under the lock that brings the bottom within reach follows from there once it closes", async () => {
      const restore = stageScreen();
      try {
        open(6);
        setWireView("azzurra/bob");
        await scrollUpTo(10);
        expect(firstInView()).toEqual({ id: "1", offset: -10 });

        await holdLock();
        setWireView(null);
        await releaseLock();
        expect(firstInView()).toEqual({ id: "1", offset: -10 });
        expect(belowTail()).toBe(10);
        expect(scrollback().dataset.follow).toBe("on");
      } finally {
        for (; held > 0; held -= 1) popOverlay(null);
        restore();
      }
    });

    // Review F4 — a re-render is the SAME lines. A message landing where its
    // arriving row was (issue 2577) is one row out and one in at the same
    // length: an arrival, and a follower is taken to the tail for it, even one
    // the lock left above new lines, where a re-render would keep their line.
    it("a message landing where its arriving row was is an arrival: a follower above the tail is taken there", async () => {
      const restore = stageScreen();
      try {
        open(12);
        setArrivals({
          "azzurra/bob": [{ nick: "Bob", fromDid: "AaZaARRDyBk", msgid: "q83vEjRWeJA", at }],
        });
        await waitFor(() => expect(belowTail()).toBe(0));
        await holdLock();
        setRows(chatOf(16));
        await waitFor(() => expect(lines()).toHaveLength(16));
        await releaseLock();
        // The premise: above the bottom, still following (#1121), the arriving
        // row still last.
        expect(belowTail()).toBeGreaterThan(50);
        expect(scrollback().dataset.follow).toBe("on");
        expect(scrollback().lastElementChild?.matches("[data-testid=scrollback-arriving]")).toBe(
          true,
        );

        batch(() => {
          setRows(chatOf(17));
          setArrivals({});
        });
        await waitFor(() => expect(lines()).toHaveLength(17));
        await waitFor(() => expect(belowTail()).toBe(0));
      } finally {
        for (; held > 0; held -= 1) popOverlay(null);
        restore();
      }
    });
  });

  // Review F4 — the precedence over the activation. A chat opened on its unread
  // divider holds the activation latch until the reader's own input, and the
  // latch puts the divider back on every rows change. A flip is not a load, so
  // the line at the top of the view stays.
  it("a flip while the window's activation still holds keeps the line at the top of the view", async () => {
    const restore = stageScreen();
    try {
      setChat({ nick: "Bob", open: true, unread: 3 });
      open(12);
      await frames(4);
      expect(within("e2e-pane").querySelector("[data-testid=unread-marker]")).not.toBeNull();
      // Placed with no input of the reader's: the latch still holds.
      scrollback().scrollTop = 70;
      expect(firstInView()).toEqual({ id: "4", offset: -10 });

      setWireView("azzurra/bob");
      expect(firstInView()).toEqual({ id: "4", offset: -10 });
      await frames(4);
      expect(firstInView()).toEqual({ id: "4", offset: -10 });
    } finally {
      restore();
    }
  });
});

// issue 2517 — the attachment card, and WHO owns the decrypted blob URL. The
// card does not outlive the surfaces that use the URL: every change to the
// chat's rows rebuilds the row objects, the scrollback's <For> recreates every
// row, and the old card unmounts. The first cut revoked its own URL there and
// took the plaintext out from under an open viewer (measured by the review).
describe("an encrypted attachment's card (issue 2517)", () => {
  const SLUG = "abcdefghijklmnopqrstuvwxyz";
  const b64 = (n: number): string => base64Unpadded(new Uint8Array(n).fill(3));
  const attachment = {
    t: "file" as const,
    url: `${location.origin}/uploads/${SLUG}`,
    key: b64(32),
    iv: b64(12),
    name: "holiday.jpg",
    mime: "image/jpeg",
    size: 1234,
    category: "image" as const,
    expires_at: "2099-01-01T00:00:00Z",
  };
  const withFile: ChatRow = {
    kind: "in",
    id: "1",
    at,
    nick: "Bob",
    ed25519: KEY,
    body: "",
    file: attachment,
  };
  const plain: ChatRow = {
    kind: "in",
    id: "2",
    at: at + 1_000,
    nick: "Bob",
    ed25519: KEY,
    body: "ciao",
  };

  let revoke: ReturnType<typeof vi.fn<(url: string) => void>>;

  beforeEach(() => {
    revoke = vi.fn<(url: string) => void>();
    vi.spyOn(URL, "revokeObjectURL").mockImplementation(revoke);
    openEncryptedFile.mockResolvedValue({
      ok: true,
      kind: "inline",
      url: "blob:probe-image",
      media: "image",
    });
    setTrust({ master: KEY, verified: true, devices: 1 });
  });

  afterEach(() => {
    closeMediaViewer();
    vi.restoreAllMocks();
  });

  // The name and the type are the peer's word, and the card draws them as
  // text: nothing in them becomes a link to follow or a channel to join,
  // whatever the scrollback's link rules come to match.
  it("draws the peer's name and type as text: nothing on the card is a link or a channel", () => {
    setRows([
      {
        ...withFile,
        file: { ...attachment, name: "www.example.org #grappa", mime: "example.org/x" },
      },
    ]);
    renderPane();
    const [row] = lines();

    expect(row?.textContent).toContain("www.example.org #grappa");
    expect(row?.textContent).toContain("example.org/x");
    expect(row?.querySelectorAll("a")).toHaveLength(0);
    expect(row?.querySelectorAll(".channel-clickable")).toHaveLength(0);
  });

  it("keeps the name in an isolate of its own, so its direction cannot reorder the rest of the card", () => {
    setRows([{ ...withFile, file: { ...attachment, name: "שלום.jpg" } }]);
    renderPane();

    expect(lines()[0]?.querySelector("bdi")?.textContent).toBe("שלום.jpg");
  });

  // issue 2513 — the ciphertext view shows what crossed IRC, never the
  // plaintext, and the card's fields crossed it sealed. The open button's
  // title names the file, so the whole trailer goes, and the line's MARKUP is
  // read, attributes included, not its text alone.
  it("draws neither the card nor the open button in the ciphertext view", () => {
    setRows([withFile]);
    renderPane();
    const open = (): Element | null | undefined =>
      lines()[0]?.querySelector("[data-testid=e2e-file-open]");
    expect(open()?.getAttribute("title")).toBe("download holiday.jpg");

    setWireView("azzurra/bob");

    expect(lines()).toHaveLength(1);
    expect(open()).toBeNull();
    expect(lines()[0]?.outerHTML).not.toContain("holiday.jpg");
  });

  it("is found by its name, as the card reads it", () => {
    setRows([withFile, plain]);
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-search-toggle"));
    fireEvent.input(screen.getByTestId("e2e-search-input"), { target: { value: "HOLIDAY" } });

    expect(lines()).toHaveLength(1);
    expect(lines()[0]?.textContent).toContain(fileCard(attachment));
  });

  // A reply quotes what the line says, and an attachment's line says 📎: the
  // card is the peer's text, and a quote puts what it holds in the body of a
  // new message.
  it("is quoted by a reply as 📎, not as its card", () => {
    setRows([withFile]);
    renderPane();
    expect(composer().value).toBe("");

    lines()[0]
      ?.querySelector(".scrollback-body")
      ?.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true }));
    // The menu acts on a fresh press only (issue 1956).
    pressAndClick(screen.getByRole("button", { name: "Reply" }));

    expect(composer().value).toContain("📎");
    expect(composer().value).not.toContain(attachment.name);
  });

  // The name is the peer's choice, not something they said to the operator.
  it("never marks its line as a mention, even when its name holds the operator's nick", () => {
    setMe({ kind: "user", id: "u1", name: "alice", is_admin: false, inserted_at: "" });
    setRows([
      { ...withFile, file: { ...attachment, name: "photo for alice and bob.jpg" } },
      { ...plain, body: "ciao alice" },
    ]);
    renderPane();
    const [file, text] = lines();

    // The control: a message that names the operator IS a mention here.
    expect(text?.classList.contains("scrollback-mention")).toBe(true);
    expect(file?.classList.contains("scrollback-mention")).toBe(false);
  });

  const openTheImage = async (): Promise<void> => {
    setRows([withFile]);
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-file-open"));
    await waitFor(() => expect(mediaViewerState()?.href).toBe("blob:probe-image"));
  };

  it("keeps the blob alive when one more message rebuilds the row under an open viewer", async () => {
    await openTheImage();

    // ONE more message: every row object is rebuilt, the old card unmounts.
    setRows([withFile, plain]);
    await waitFor(() => expect(lines()).toHaveLength(2));

    expect(revoke).not.toHaveBeenCalled();
    expect(mediaViewerState()?.href).toBe("blob:probe-image");
  });

  it("revokes the blob once the viewer closes", async () => {
    await openTheImage();

    closeMediaViewer();
    await waitFor(() => expect(revoke).toHaveBeenCalledWith("blob:probe-image"));
  });

  // The viewer and the player are two owners of one registry: a source that
  // moves on one of them must not collect the URL the OTHER still names.
  it("keeps a viewer URL when the player tunes elsewhere, and revokes it when the viewer closes", async () => {
    await openTheImage();

    // The player takes a source of its own: the image's URL is still the
    // viewer's, so the registry must not collect it.
    playAudio("blob:another-source", "radio");
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(revoke).not.toHaveBeenCalled();
    expect(mediaViewerState()?.href).toBe("blob:probe-image");

    closeMediaViewer();
    await waitFor(() => expect(revoke).toHaveBeenCalledWith("blob:probe-image"));
    closeAudio();
  });

  // The card went away between the mint and the hand-over: nobody would ever
  // name that URL, so nobody would revoke it. The card revokes it on the spot
  // and opens nothing.
  it("revokes a URL minted after its card went away, and opens nothing", async () => {
    let settle: (outcome: unknown) => void = () => {};
    openEncryptedFile.mockImplementation(
      () =>
        new Promise((resolve) => {
          settle = resolve;
        }),
    );
    setRows([withFile]);
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-file-open"));
    const signal = openEncryptedFile.mock.calls[0]?.[1] as AbortSignal;
    expect(signal.aborted).toBe(false);

    // ONE more message rebuilds every row: the card that started the open goes.
    setRows([withFile, plain]);
    await waitFor(() => expect(lines()).toHaveLength(2));
    expect(signal.aborted).toBe(true);
    settle({ ok: true, kind: "inline", url: "blob:late", media: "image" });

    await waitFor(() => expect(revoke).toHaveBeenCalledWith("blob:late"));
    expect(mediaViewerState()).toBeNull();
  });

  // The player half of the MAJOR's cure, unpinned until now: a row rebuild
  // unmounts the card, and the docked player keeps naming the decrypted URL.
  // A registry that only counted the viewer collected it there.
  it("keeps a player URL while the player names it, across a row rebuild", async () => {
    openEncryptedFile.mockResolvedValue({
      ok: true,
      kind: "inline",
      url: "blob:probe-audio",
      media: "audio",
    });
    setRows([withFile]);
    renderPane();
    fireEvent.click(screen.getByTestId("e2e-file-open"));
    await waitFor(() => expect(activeAudio()?.href).toBe("blob:probe-audio"));

    // ONE more message rebuilds every row and unmounts the card.
    setRows([withFile, plain]);
    await waitFor(() => expect(lines()).toHaveLength(2));
    // The viewer moves onto a source of its own: nobody but the player names
    // the audio URL now, and it must stay alive.
    openMediaViewer("blob:other-image", "image");
    await new Promise((resolve) => setTimeout(resolve, 0));

    expect(revoke).not.toHaveBeenCalled();
    expect(activeAudio()?.href).toBe("blob:probe-audio");

    closeAudio();
    await waitFor(() => expect(revoke).toHaveBeenCalledWith("blob:probe-audio"));
  });
});
