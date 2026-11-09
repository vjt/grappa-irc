import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

type EventHandler = (payload: { kind: string; [k: string]: unknown }) => void;

const channelMock = vi.hoisted(() => {
  const handlers: EventHandler[] = [];
  return {
    handlers,
    on: vi.fn((event: string, fn: EventHandler) => {
      if (event === "event") handlers.push(fn);
    }),
    fireEvent: (payload: { kind: string; [k: string]: unknown }) => {
      for (const h of handlers) h(payload);
    },
    reset: () => {
      handlers.length = 0;
    },
  };
});

vi.mock("../lib/socket", () => ({
  joinUser: vi.fn(() => ({ on: channelMock.on })),
  joinChannel: vi.fn(),
}));

vi.mock("../lib/networks", () => ({
  // #1861 — casemappingForSlug (lib/casemapping.ts) resolves the fold
  // through this map, so the mock has to carry it.
  networkIdBySlug: () => undefined,
  user: vi.fn(() => ({ kind: "user", id: "u1", name: "vjt", is_admin: false, inserted_at: "x" })),
  refetchChannels: vi.fn(),
  refetchNetworks: vi.fn(),
  // issue 2219 — the detach arm reads the `/me` envelope back as well as
  // `GET /networks`, so the mock carries both refetches.
  refetchUser: vi.fn(),
  networks: vi.fn(() => []),
  mutateNetworkNick: vi.fn(),
}));

vi.mock("../lib/auth", () => ({
  token: vi.fn(() => "t1"),
  socketUserName: vi.fn(() => "vjt"),
  clearLocalAuth: vi.fn(),
}));

vi.mock("../lib/queryWindows", () => ({
  setQueryWindowsByNetwork: vi.fn(),
  queryWindowsByNetwork: vi.fn(() => ({})),
  closeQueryWindowState: vi.fn(),
  openQueryWindowState: vi.fn(),
}));

vi.mock("../lib/windowState", () => ({
  setPending: vi.fn(),
  setInvited: vi.fn(),
  setJoined: vi.fn(),
  setFailed: vi.fn(),
  setKicked: vi.fn(),
  forceParted: vi.fn(),
}));

vi.mock("../lib/awayStatus", () => ({
  setAwayState: vi.fn(),
}));

vi.mock("../lib/reconnectingStatus", () => ({
  setReconnecting: vi.fn(),
}));

vi.mock("../lib/floodSever", () => ({
  setSeveredForFlood: vi.fn(),
}));

vi.mock("../lib/home", () => ({
  patchHomeNetwork: vi.fn(),
}));

vi.mock("../lib/mentionsWindow", () => ({
  setMentionsBundle: vi.fn(),
  clearMentionsBundle: vi.fn(),
}));

vi.mock("../lib/selection", () => ({
  selectedChannel: vi.fn(() => null),
  setSelectedChannel: vi.fn(),
  applySeedEnvelope: vi.fn(),
  // issue 2059 — bucket D is fed from the event now, not only from the
  // `networks()` sample. This file mocks selection wholesale, so a port
  // missing here is a TypeError inside the dispatch arm rather than a
  // missing assertion: the three `setReconnecting` arms below went red on
  // it, two statements before the line they were testing.
  noteConnectionState: vi.fn(),
  // issue 2096 — the archive_purged arm now drops the server seed for the
  // purged key as well. Same reason as `noteConnectionState` above: this file
  // mocks selection wholesale, so an absent port is a TypeError two statements
  // before the assertion, not a missing assertion.
  clearServerSeedCount: vi.fn(),
}));

vi.mock("../lib/bundleHash", () => ({
  setServerBundleHash: vi.fn(),
  setServerBundleVersion: vi.fn(),
}));

vi.mock("../lib/peerAway", () => ({
  setPeerAway: vi.fn(),
}));

vi.mock("../lib/lusersBundle", () => ({
  applyLusersBundle: vi.fn(),
  markLusersRequested: vi.fn(),
  clearLusersRequested: vi.fn(),
}));

vi.mock("../lib/serverReplyModal", () => ({
  setServerReply: vi.fn(),
}));

vi.mock("../lib/whowasCard", () => ({
  setWhowasBundle: vi.fn(),
}));

vi.mock("../lib/banlistCard", () => ({
  setBanlistBundle: vi.fn(),
}));

vi.mock("../lib/inviteAck", () => ({
  appendInviteAck: vi.fn(),
}));

vi.mock("../lib/whoisCard", () => ({
  setWhoisBundle: vi.fn(),
}));

vi.mock("../lib/railWhois", () => ({
  ingestRailWhois: vi.fn(),
}));

vi.mock("../lib/archive", () => ({
  loadArchive: vi.fn(),
}));

vi.mock("../lib/scrollback", () => ({
  purgeScrollback: vi.fn(),
}));

vi.mock("../lib/reconnectBackfill", () => ({
  clearSeen: vi.fn(),
}));

vi.mock("../lib/channelDirectory", () => ({
  onDirectoryProgress: vi.fn(),
  onDirectoryComplete: vi.fn(),
  onDirectoryFailed: vi.fn(),
}));

// Only the SEED is stubbed. `isupportEntryFromWire` is the pure wire→store
// fold both doors share (#1108), and stubbing it would make the assertion
// below about the mock instead of about what lands in the store.
vi.mock("../lib/isupport", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/isupport")>()),
  seedIsupport: vi.fn(),
}));

vi.mock("../lib/umodes", () => ({
  seedUmodes: vi.fn(),
}));

vi.mock("../lib/e2e/pairing", () => ({
  catchUpPairings: vi.fn(),
  deliverPairingEvent: vi.fn(),
}));

vi.mock("../lib/e2e/pairingOffer", () => ({
  deliverPairingOffer: vi.fn(),
  pairingOfferEnded: vi.fn(),
}));

vi.mock("../lib/e2eRequests", () => ({
  putE2eRequest: vi.fn(),
  dropE2eRequest: vi.fn(),
  reloadE2eRequests: vi.fn(),
}));

vi.mock("../lib/encryptedChats", () => ({
  drainEveryNetwork: vi.fn(),
  encryptedSendDropped: vi.fn(async () => undefined),
  encryptedPeerAbsent: vi.fn(async () => undefined),
}));

// issue 2577 — a peer's encrypted message on its way: the store owns what it
// shows (its own suite); the topic hands it the three pushes that drive it.
vi.mock("../lib/encryptedArriving", () => ({
  e2eIncoming: vi.fn(),
  e2eIncomingLost: vi.fn(),
  e2eMessageQueued: vi.fn(async () => undefined),
}));

// issue 2584 — the command counts have no event (vjt's ruling, Q3): each
// (re)join re-fetches them, beside the alias list.
vi.mock("../lib/commandUsage", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/commandUsage")>()),
  refreshCommandCounts: vi.fn(async () => undefined),
}));

vi.mock("../lib/supportedUmodes", () => ({
  seedSupportedUmodes: vi.fn(),
}));

// #100 — builds a valid connection_state_changed payload (the narrower
// requires the full set of top-level + nested `network` fields).
//
// #1393d — `recoverable` joined that set. It was omitted here while the arm
// defaulted a missing one to `false`; `Grappa.Networks.Wire.home_network_row/0`
// declares it a plain `boolean()`, so a row without it is not a row.
function connectionStateChanged(slug: string, to: "connected" | "parked" | "failed") {
  return {
    kind: "connection_state_changed",
    user_id: "u1",
    network_id: 1,
    network_slug: slug,
    from: "connected",
    to,
    reason: to === "connected" ? null : "test reason",
    at: "2026-07-10T00:00:00Z",
    network: {
      slug,
      nick: "vjt-grappa",
      connection_state: to,
      connection_state_reason: to === "connected" ? null : "test reason",
      connection_state_changed_at: "2026-07-10T00:00:00Z",
      recoverable: false,
    },
  };
}

describe("userTopic", () => {
  beforeEach(async () => {
    vi.clearAllMocks();
    channelMock.reset();
    // Re-import to trigger the createRoot side-effect anew per test.
    vi.resetModules();
    await import("../lib/userTopic");
  });

  afterEach(() => {
    vi.clearAllMocks();
  });

  it("joins the user topic when user resolves", async () => {
    const socket = await import("../lib/socket");
    expect(socket.joinUser).toHaveBeenCalledWith("vjt", expect.any(Function));
  });

  // issue 2430 — pushes are not replayed, so every (re)join re-fetches what
  // a push would have announced: the offline E2E inbox and, X1, every live
  // pairing channel (a handshake whose doorbell was lost waits out the TTL).
  it("on every join catches up the E2E inbox, the pairing channels, the encrypted chat requests and the command counts", async () => {
    const socket = await import("../lib/socket");
    const pairing = await import("../lib/e2e/pairing");
    const chats = await import("../lib/encryptedChats");
    const requests = await import("../lib/e2eRequests");
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    const onJoinOk = vi.mocked(socket.joinUser).mock.calls[0]?.[1] as () => void;
    onJoinOk();
    onJoinOk();
    expect(pairing.catchUpPairings).toHaveBeenCalledTimes(2);
    expect(chats.drainEveryNetwork).toHaveBeenCalledTimes(2);
    // issue 2486 — and the requests to start an encrypted chat.
    expect(requests.reloadE2eRequests).toHaveBeenCalledTimes(2);
    // issue 2584 — and the command counts the `/` menu orders by.
    const usage = await import("../lib/commandUsage");
    expect(usage.refreshCommandCounts).toHaveBeenCalledTimes(2);
    // The join also hydrates three settings lists, which fail here on the
    // stubbed socket and fetch and warn: let them settle before restoring.
    await new Promise((r) => setTimeout(r, 10));
    warn.mockRestore();
  });

  it("calls refetchChannels on channels_changed event", async () => {
    const networks = await import("../lib/networks");
    channelMock.fireEvent({ kind: "channels_changed" });
    expect(networks.refetchChannels).toHaveBeenCalled();
  });

  it("does NOT call refetchChannels on unrelated event payloads", async () => {
    const networks = await import("../lib/networks");
    // CP16 B5: payloads are narrowed via WireUserEvent discriminated
    // union; assertNever fires loudly on an unknown kind. Pick another
    // valid arm (away_confirmed) to verify the dispatch is exclusive —
    // it must not collateral-trigger refetchChannels.
    channelMock.fireEvent({
      kind: "away_confirmed",
      network: "azzurra",
      state: "away",
    });
    expect(networks.refetchChannels).not.toHaveBeenCalled();
  });

  // C1.3: query_windows_list event populates queryWindowsByNetwork state.
  //
  // The server sends string keys (JSON objects always have string keys),
  // e.g. {"1": [{target_nick: "alice", opened_at: "..."}]}. cicchetto
  // must coerce string keys to integers and snake_case field names to
  // camelCase before calling setQueryWindowsByNetwork.
  it("query_windows_list event calls setQueryWindowsByNetwork with parsed state", async () => {
    const qw = await import("../lib/queryWindows");
    // S43 — the server emits `network_id` on each entry (redundant with
    // the map key); the narrower now validates it, so realistic mocks
    // carry it. `parseWindowsMap` still derives the key from the map key.
    channelMock.fireEvent({
      kind: "query_windows_list",
      windows: {
        "1": [{ network_id: 1, target_nick: "alice", opened_at: "2026-05-04T10:00:00Z" }],
        "2": [
          { network_id: 2, target_nick: "bob", opened_at: "2026-05-04T11:00:00Z" },
          { network_id: 2, target_nick: "carol", opened_at: "2026-05-04T12:00:00Z" },
        ],
      },
    });
    expect(qw.setQueryWindowsByNetwork).toHaveBeenCalledWith({
      1: [{ targetNick: "alice", openedAt: "2026-05-04T10:00:00Z" }],
      2: [
        { targetNick: "bob", openedAt: "2026-05-04T11:00:00Z" },
        { targetNick: "carol", openedAt: "2026-05-04T12:00:00Z" },
      ],
    });
  });

  it("query_windows_list event with empty windows calls setQueryWindowsByNetwork({})", async () => {
    const qw = await import("../lib/queryWindows");
    channelMock.fireEvent({ kind: "query_windows_list", windows: {} });
    expect(qw.setQueryWindowsByNetwork).toHaveBeenCalledWith({});
  });

  // S43 — a malformed entry (here: missing the required `network_id`)
  // drops the WHOLE event at the narrower rather than admitting a
  // half-typed window map via a bare cast.
  it("query_windows_list event drops on a malformed entry (no network_id)", async () => {
    const qw = await import("../lib/queryWindows");
    channelMock.fireEvent({
      kind: "query_windows_list",
      windows: { "1": [{ target_nick: "alice", opened_at: "2026-05-04T10:00:00Z" }] },
    });
    expect(qw.setQueryWindowsByNetwork).not.toHaveBeenCalled();
  });

  it("unrelated events do NOT call setQueryWindowsByNetwork", async () => {
    const qw = await import("../lib/queryWindows");
    channelMock.fireEvent({ kind: "channels_changed" });
    expect(qw.setQueryWindowsByNetwork).not.toHaveBeenCalled();
  });

  // issue 2430 — grappa accepted an encrypted message and dropped it unsent.
  it("hands e2e_send_dropped to the encrypted chats, by network, msgid and reason", async () => {
    const encrypted = await import("../lib/encryptedChats");
    channelMock.fireEvent({
      kind: "e2e_send_dropped",
      network: "azzurra",
      target: "vjt-claude",
      msgid: "Zm9vYmFyMDE",
      reason: "late",
    });
    expect(encrypted.encryptedSendDropped).toHaveBeenCalledWith("azzurra", "Zm9vYmFyMDE", "late");
  });

  // issue 2577 — grappa announces a peer's message at its first line, says
  // when it will not arrive, and queues it when whole: each push reaches the
  // store that shows it, whole, and nothing else does.
  it("hands e2e_incoming, e2e_incoming_lost and e2e_message to the arriving store, payload whole", async () => {
    const arriving = await import("../lib/encryptedArriving");
    const incoming = {
      kind: "e2e_incoming",
      network: "azzurra",
      from: "Bob",
      from_did: "AaZaARRDyBk",
      to: "*",
      msgid: "q83vEjRWeJA",
    };
    const lost = {
      kind: "e2e_incoming_lost",
      network: "azzurra",
      from_did: "AaZaARRDyBk",
      to: "8oQnELjX3ZU",
      msgid: "q83vEjRWeJA",
    };
    channelMock.fireEvent(incoming);
    expect(arriving.e2eIncoming).toHaveBeenCalledWith(incoming);
    expect(arriving.e2eIncomingLost).not.toHaveBeenCalled();
    channelMock.fireEvent(lost);
    expect(arriving.e2eIncomingLost).toHaveBeenCalledWith(lost);

    const queued = {
      kind: "e2e_message",
      id: 7,
      network: "azzurra",
      from: "Bob",
      from_did: "AaZaARRDyBk",
      to_did: "8oQnELjX3ZU",
      verb: "msg",
      msgid: "q83vEjRWeJA",
      payload: '{"ck":"x","bodies":{"a":"b"}}',
      own: false,
    };
    channelMock.fireEvent(queued);
    expect(arriving.e2eMessageQueued).toHaveBeenCalledWith(queued);
    expect(arriving.e2eIncoming).toHaveBeenCalledTimes(1);
  });

  it("drops an e2e_incoming missing its msgid before the store sees it", async () => {
    const arriving = await import("../lib/encryptedArriving");
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    channelMock.fireEvent({
      kind: "e2e_incoming",
      network: "azzurra",
      from: "Bob",
      from_did: "AaZaARRDyBk",
      to: "*",
    });
    expect(arriving.e2eIncoming).not.toHaveBeenCalled();
    warn.mockRestore();
  });

  // issue 2497 — a 401 named a nick: what waits for its keys fails now.
  it("hands no_such_nick to the encrypted chats, by network and nick", async () => {
    const encrypted = await import("../lib/encryptedChats");
    channelMock.fireEvent({ kind: "no_such_nick", network: "azzurra", nick: "Ghost" });
    expect(encrypted.encryptedPeerAbsent).toHaveBeenCalledWith("azzurra", "Ghost");
  });

  // issue 2430 X1 — the pairing relay's two pushes go to the pairing channel.
  it("hands e2e_pairing_message and e2e_pairing_closed to the pairing channel", async () => {
    const pairing = await import("../lib/e2e/pairing");
    const ring = {
      kind: "e2e_pairing_message",
      rendezvous_id: "AbCdEfGhIjKlMnOpQrStUv",
      seq: 2,
      from: "joiner",
    };
    const end = {
      kind: "e2e_pairing_closed",
      rendezvous_id: "AbCdEfGhIjKlMnOpQrStUv",
      reason: "expired",
    };
    channelMock.fireEvent(ring);
    channelMock.fireEvent(end);
    expect(pairing.deliverPairingEvent).toHaveBeenNthCalledWith(1, ring);
    expect(pairing.deliverPairingEvent).toHaveBeenNthCalledWith(2, end);
  });

  // issue 2537 — a pairing offered to the account's devices; the offer ends
  // when someone joins (the first message) or the rendezvous closes.
  it("hands e2e_pairing_offered to the offer, and ends it on that rendezvous's message or close", async () => {
    const offer = await import("../lib/e2e/pairingOffer");
    const offered = {
      kind: "e2e_pairing_offered",
      rendezvous_id: "AbCdEfGhIjKlMnOpQrStUv",
      curve: "fJKDF4omlQo87Jaqp5pqfZqg9TcQO1PG5lS1Kzz5FIA",
      expires_at: "2026-11-05T00:05:00Z",
    };
    channelMock.fireEvent(offered);
    expect(offer.deliverPairingOffer).toHaveBeenCalledWith(offered);

    channelMock.fireEvent({
      kind: "e2e_pairing_message",
      rendezvous_id: "AbCdEfGhIjKlMnOpQrStUv",
      seq: 1,
      from: "joiner",
    });
    channelMock.fireEvent({
      kind: "e2e_pairing_closed",
      rendezvous_id: "ZyXwVuTsRqPoNmLkJiHgFe",
      reason: "replaced",
    });
    expect(offer.pairingOfferEnded).toHaveBeenNthCalledWith(1, "AbCdEfGhIjKlMnOpQrStUv");
    expect(offer.pairingOfferEnded).toHaveBeenNthCalledWith(2, "ZyXwVuTsRqPoNmLkJiHgFe");
  });

  it("drops an offer of the wrong shape before the offer sees it", async () => {
    const offer = await import("../lib/e2e/pairingOffer");
    vi.mocked(offer.deliverPairingOffer).mockClear();
    channelMock.fireEvent({ kind: "e2e_pairing_offered", rendezvous_id: "x", curve: 42 });
    expect(offer.deliverPairingOffer).not.toHaveBeenCalled();
  });

  it("drops a pairing push of the wrong shape before the pairing channel sees it", async () => {
    const pairing = await import("../lib/e2e/pairing");
    vi.mocked(pairing.deliverPairingEvent).mockClear();
    channelMock.fireEvent({ kind: "e2e_pairing_closed", rendezvous_id: "x", reason: "bored" });
    expect(pairing.deliverPairingEvent).not.toHaveBeenCalled();
  });

  // issue 2486 — a request to start an encrypted chat, and its going.
  it("hands e2e_request and e2e_request_gone to the requests mirror, by network", async () => {
    const requests = await import("../lib/e2eRequests");
    const request = {
      id: 7,
      peer: "Bob",
      state: "incoming",
      payload: '{"v":2,"master":"M4ST3R"}',
      at: "2026-11-01T12:00:00Z",
      expires_at: "2026-11-02T12:00:00Z",
    };
    channelMock.fireEvent({ kind: "e2e_request", network: "azzurra", request });
    channelMock.fireEvent({ kind: "e2e_request_gone", network: "azzurra", id: 7 });
    expect(requests.putE2eRequest).toHaveBeenCalledWith("azzurra", request);
    expect(requests.dropE2eRequest).toHaveBeenCalledWith("azzurra", 7);
  });

  it("drops a request push of the wrong shape before the mirror sees it", async () => {
    const requests = await import("../lib/e2eRequests");
    channelMock.fireEvent({
      kind: "e2e_request",
      network: "azzurra",
      request: { id: 7, peer: "Bob", state: "pondering", payload: null, at: "x", expires_at: null },
    });
    channelMock.fireEvent({ kind: "e2e_request_gone", network: "azzurra", id: "7" });
    expect(requests.putE2eRequest).not.toHaveBeenCalled();
    expect(requests.dropE2eRequest).not.toHaveBeenCalled();
  });

  // BUG1-FIX: own_nick_changed event updates network nick in memory.
  describe("own_nick_changed event (BUG1-FIX)", () => {
    it("calls mutateNetworkNick with the new nick on own_nick_changed", async () => {
      const networks = await import("../lib/networks");
      channelMock.fireEvent({
        kind: "own_nick_changed",
        network_id: 42,
        nick: "vjt-grappa",
      });
      expect(networks.mutateNetworkNick).toHaveBeenCalledWith(42, "vjt-grappa");
    });

    it("does NOT call mutateNetworkNick for unrelated events", async () => {
      const networks = await import("../lib/networks");
      channelMock.fireEvent({ kind: "channels_changed" });
      expect(networks.mutateNetworkNick).not.toHaveBeenCalled();
    });

    it("handles repeated own_nick_changed events (nick rotation)", async () => {
      const networks = await import("../lib/networks");
      channelMock.fireEvent({ kind: "own_nick_changed", network_id: 1, nick: "grappa-1" });
      channelMock.fireEvent({ kind: "own_nick_changed", network_id: 1, nick: "grappa-2" });
      expect(networks.mutateNetworkNick).toHaveBeenCalledTimes(2);
      expect(networks.mutateNetworkNick).toHaveBeenNthCalledWith(1, 1, "grappa-1");
      expect(networks.mutateNetworkNick).toHaveBeenNthCalledWith(2, 1, "grappa-2");
    });
  });

  // #606 — whois_bundle routing by server-marked `source`. The single-slot
  // scrollback card (setWhoisBundle) takes ONLY user bundles; the per-nick
  // rail cache (ingestRailWhois) takes rail bundles AND user bundles for the
  // nick the rail is currently showing (a free refresh, not a race).
  describe("whois_bundle source routing (#606)", () => {
    const whoisBundleEvent = (overrides: Record<string, unknown> = {}) => ({
      kind: "whois_bundle",
      network: "azzurra",
      target: "alice",
      source: "user",
      user: null,
      host: null,
      realname: null,
      server: null,
      server_info: null,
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
      ...overrides,
    });

    it("routes a source:user bundle to the scrollback card ONLY (rail not showing it)", async () => {
      const whoisCard = await import("../lib/whoisCard");
      const railWhois = await import("../lib/railWhois");
      channelMock.fireEvent(whoisBundleEvent({ source: "user" }));
      expect(whoisCard.setWhoisBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ target: "alice", source: "user" }),
      );
      expect(railWhois.ingestRailWhois).not.toHaveBeenCalled();
    });

    it("routes a source:rail bundle to the rail cache ONLY (never the scrollback card)", async () => {
      const whoisCard = await import("../lib/whoisCard");
      const railWhois = await import("../lib/railWhois");
      channelMock.fireEvent(whoisBundleEvent({ source: "rail" }));
      expect(railWhois.ingestRailWhois).toHaveBeenCalledWith(
        "azzurra",
        "alice",
        expect.objectContaining({ target: "alice", source: "rail" }),
      );
      expect(whoisCard.setWhoisBundle).not.toHaveBeenCalled();
    });

    it("routes a source:user bundle to BOTH when the rail is showing that nick", async () => {
      const selection = await import("../lib/selection");
      const whoisCard = await import("../lib/whoisCard");
      const railWhois = await import("../lib/railWhois");
      vi.mocked(selection.selectedChannel).mockReturnValue({
        networkSlug: "azzurra",
        channelName: "Alice", // case-shift: nickEquals folds (#525)
        kind: "query",
      });
      channelMock.fireEvent(whoisBundleEvent({ source: "user" }));
      expect(whoisCard.setWhoisBundle).toHaveBeenCalledTimes(1);
      expect(railWhois.ingestRailWhois).toHaveBeenCalledTimes(1);
    });

    // issue 2499 — an encrypted query's rail shows its peer's card too.
    it("routes a source:user bundle to BOTH when an encrypted window shows that nick", async () => {
      const selection = await import("../lib/selection");
      const { encryptedWindowName } = await import("../lib/windowKinds");
      const whoisCard = await import("../lib/whoisCard");
      const railWhois = await import("../lib/railWhois");
      vi.mocked(selection.selectedChannel).mockReturnValue({
        networkSlug: "azzurra",
        channelName: encryptedWindowName("Alice"),
        kind: "encrypted",
      });
      channelMock.fireEvent(whoisBundleEvent({ source: "user" }));
      expect(whoisCard.setWhoisBundle).toHaveBeenCalledTimes(1);
      expect(railWhois.ingestRailWhois).toHaveBeenCalledTimes(1);
    });

    it("does NOT refresh the rail from a user bundle for a DIFFERENT shown nick", async () => {
      const selection = await import("../lib/selection");
      const whoisCard = await import("../lib/whoisCard");
      const railWhois = await import("../lib/railWhois");
      vi.mocked(selection.selectedChannel).mockReturnValue({
        networkSlug: "azzurra",
        channelName: "bob",
        kind: "query",
      });
      channelMock.fireEvent(whoisBundleEvent({ source: "user", target: "alice" }));
      expect(whoisCard.setWhoisBundle).toHaveBeenCalledTimes(1);
      expect(railWhois.ingestRailWhois).not.toHaveBeenCalled();
    });

    it("treats an absent source as 'user' (old server / replayed payload)", async () => {
      const whoisCard = await import("../lib/whoisCard");
      const railWhois = await import("../lib/railWhois");
      const ev = whoisBundleEvent();
      // biome-ignore lint/performance/noDelete: exercising an absent wire key
      delete (ev as Record<string, unknown>).source;
      channelMock.fireEvent(ev);
      expect(whoisCard.setWhoisBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ target: "alice", source: "user" }),
      );
      expect(railWhois.ingestRailWhois).not.toHaveBeenCalled();
    });
  });

  // #216 — isupport_changed seeds the per-network capability store.
  describe("isupport_changed event (#216)", () => {
    // #1393d — the three arrays are part of the envelope now, so the
    // fixture that seeds a capability table has to carry them.
    const isupportEvent = (overrides: Record<string, unknown> = {}) => ({
      kind: "isupport_changed",
      network_id: 7,
      chanmodes_a: ["b", "e", "I"],
      chanmodes_b: ["k"],
      chanmodes_c: ["l"],
      chanmodes_d: ["n", "t", "s"],
      list_modes_queryable: ["b", "e", "I"],
      prefix: { q: "~", o: "@", v: "+" },
      prefix_order: ["q", "o", "v"],
      chantypes: ["#", "&"],
      ...overrides,
    });

    it("calls seedIsupport with the narrowed capability table", async () => {
      const isupport = await import("../lib/isupport");
      channelMock.fireEvent(isupportEvent());
      expect(isupport.seedIsupport).toHaveBeenCalledWith(7, {
        chanmodes: { a: ["b", "e", "I"], b: ["k"], c: ["l"], d: ["n", "t", "s"] },
        prefix: { q: "~", o: "@", v: "+" },
        // #1393d — all three come off the wire now. The values the narrower
        // used to invent here (["b"], [], the RFC 2812 sigil class) were the
        // subject of vjt's strict ruling: the typespec makes every one of
        // them required, so an envelope without them is not an envelope from
        // an older grappa — it is not an envelope.
        listModesQueryable: ["b", "e", "I"],
        prefixOrder: ["q", "o", "v"],
        chantypes: ["#", "&"],
        casemapping: "ascii",
        // Still tolerant, and deliberately so: `maxlist` / `nicklen` /
        // `channellen` / `topiclen` / the frame budget degrade to "nothing
        // advertised", which is a state the server can genuinely be in.
        maxlist: {},
        nicklen: null,
        channellen: null,
        topiclen: null,
        // #1108 — this envelope carried no budget, so none is seeded.
        frameBudgetBase: null,
        // issue 2430 — nor a network name: an order challenge then goes
        // unanswered, never matched against a guess.
        network: null,
      });
    });

    // #1393d — the behaviour this slice changed, at the dispatch door rather
    // than in the narrower: an envelope from a BEAM that predates the three
    // fields no longer seeds a half-invented capability table, it seeds
    // nothing at all. That is the trade the ruling bought — a visible dead
    // /banlist over an invisible wrong one.
    it("drops an envelope predating the three required arrays", async () => {
      const isupport = await import("../lib/isupport");
      vi.mocked(isupport.seedIsupport).mockClear();
      const {
        list_modes_queryable: _a,
        prefix_order: _b,
        chantypes: _c,
        ...predating
      } = isupportEvent();
      channelMock.fireEvent(predating);
      expect(isupport.seedIsupport).not.toHaveBeenCalled();
    });

    // #1255 — the live door, carrying what the network really advertised.
    it("seeds the widened per-network facts a 005 published", async () => {
      const isupport = await import("../lib/isupport");
      channelMock.fireEvent(
        isupportEvent({
          chantypes: ["#", "&"],
          casemapping: "rfc1459",
          maxlist: { b: 100, e: 100, I: 100 },
          nicklen: 30,
          channellen: 200,
          topiclen: 307,
        }),
      );
      expect(isupport.seedIsupport).toHaveBeenCalledWith(
        7,
        expect.objectContaining({
          chantypes: ["#", "&"],
          casemapping: "rfc1459",
          maxlist: { b: 100, e: 100, I: 100 },
          nicklen: 30,
          channellen: 200,
          topiclen: 307,
        }),
      );
    });

    // #1108 — the LIVE 005 door. The frame budget rides the same event, and
    // the compose box's warning is dark until it lands here.
    it("seeds the frame budget the 005 published", async () => {
      const isupport = await import("../lib/isupport");
      channelMock.fireEvent(isupportEvent({ frame_budget_base: 393 }));
      expect(isupport.seedIsupport).toHaveBeenCalledWith(
        7,
        expect.objectContaining({ frameBudgetBase: 393 }),
      );
    });

    it("drops isupport_changed with a non-number network_id (narrower rejects)", async () => {
      const isupport = await import("../lib/isupport");
      vi.mocked(isupport.seedIsupport).mockClear();
      channelMock.fireEvent({
        kind: "isupport_changed",
        network_id: "seven",
        chanmodes_a: [],
        chanmodes_b: [],
        chanmodes_c: [],
        chanmodes_d: [],
        prefix: {},
      });
      expect(isupport.seedIsupport).not.toHaveBeenCalled();
    });

    it("drops isupport_changed with a malformed chanmodes class (narrower rejects)", async () => {
      const isupport = await import("../lib/isupport");
      vi.mocked(isupport.seedIsupport).mockClear();
      channelMock.fireEvent({
        kind: "isupport_changed",
        network_id: 7,
        chanmodes_a: [],
        chanmodes_b: [],
        chanmodes_c: [],
        chanmodes_d: [1, 2, 3],
        prefix: {},
      });
      expect(isupport.seedIsupport).not.toHaveBeenCalled();
    });
  });

  // #229 — umode_changed seeds the per-network umode store.
  describe("umode_changed event (#229)", () => {
    it("calls seedUmodes with the narrowed letter list", async () => {
      const umodes = await import("../lib/umodes");
      channelMock.fireEvent({
        kind: "umode_changed",
        network_id: 7,
        modes: ["S", "i", "w"],
      });
      expect(umodes.seedUmodes).toHaveBeenCalledWith(7, ["S", "i", "w"]);
    });

    it("accepts an empty umode list (all modes cleared)", async () => {
      const umodes = await import("../lib/umodes");
      vi.mocked(umodes.seedUmodes).mockClear();
      channelMock.fireEvent({ kind: "umode_changed", network_id: 7, modes: [] });
      expect(umodes.seedUmodes).toHaveBeenCalledWith(7, []);
    });

    it("drops umode_changed with a non-number network_id (narrower rejects)", async () => {
      const umodes = await import("../lib/umodes");
      vi.mocked(umodes.seedUmodes).mockClear();
      channelMock.fireEvent({ kind: "umode_changed", network_id: "seven", modes: ["i"] });
      expect(umodes.seedUmodes).not.toHaveBeenCalled();
    });

    it("drops umode_changed whose modes contain a non-string (narrower rejects)", async () => {
      const umodes = await import("../lib/umodes");
      vi.mocked(umodes.seedUmodes).mockClear();
      channelMock.fireEvent({ kind: "umode_changed", network_id: 7, modes: ["i", 42] });
      expect(umodes.seedUmodes).not.toHaveBeenCalled();
    });

    it("drops umode_changed with a non-array modes (narrower rejects)", async () => {
      const umodes = await import("../lib/umodes");
      vi.mocked(umodes.seedUmodes).mockClear();
      channelMock.fireEvent({ kind: "umode_changed", network_id: 7, modes: "iwS" });
      expect(umodes.seedUmodes).not.toHaveBeenCalled();
    });
  });

  // #249 — supported_umodes_changed seeds the per-network supported-umode store.
  describe("supported_umodes_changed event (#249)", () => {
    it("calls seedSupportedUmodes with the narrowed advertised letter list", async () => {
      const supported = await import("../lib/supportedUmodes");
      channelMock.fireEvent({
        kind: "supported_umodes_changed",
        network_id: 7,
        modes: ["g", "i", "k", "o", "r", "s", "w"],
      });
      expect(supported.seedSupportedUmodes).toHaveBeenCalledWith(7, [
        "g",
        "i",
        "k",
        "o",
        "r",
        "s",
        "w",
      ]);
    });

    it("accepts an empty advertised list", async () => {
      const supported = await import("../lib/supportedUmodes");
      vi.mocked(supported.seedSupportedUmodes).mockClear();
      channelMock.fireEvent({ kind: "supported_umodes_changed", network_id: 7, modes: [] });
      expect(supported.seedSupportedUmodes).toHaveBeenCalledWith(7, []);
    });

    it("drops supported_umodes_changed with a non-number network_id (narrower rejects)", async () => {
      const supported = await import("../lib/supportedUmodes");
      vi.mocked(supported.seedSupportedUmodes).mockClear();
      channelMock.fireEvent({
        kind: "supported_umodes_changed",
        network_id: "seven",
        modes: ["i"],
      });
      expect(supported.seedSupportedUmodes).not.toHaveBeenCalled();
    });

    it("drops supported_umodes_changed whose modes contain a non-string (narrower rejects)", async () => {
      const supported = await import("../lib/supportedUmodes");
      vi.mocked(supported.seedSupportedUmodes).mockClear();
      channelMock.fireEvent({ kind: "supported_umodes_changed", network_id: 7, modes: ["i", 42] });
      expect(supported.seedSupportedUmodes).not.toHaveBeenCalled();
    });

    it("drops supported_umodes_changed with a non-array modes (narrower rejects)", async () => {
      const supported = await import("../lib/supportedUmodes");
      vi.mocked(supported.seedSupportedUmodes).mockClear();
      channelMock.fireEvent({ kind: "supported_umodes_changed", network_id: 7, modes: "iwS" });
      expect(supported.seedSupportedUmodes).not.toHaveBeenCalled();
    });
  });

  // CP17: server-driven `:pending` window-state origination. Server's
  // `record_in_flight_join/2` emits `kind: "window_pending"` on
  // `Topic.user/1` (NOT per-channel — chicken-and-egg: cic only joins
  // per-channel after seeing :pending in windowStateByChannel). The
  // user-topic dispatcher mirrors into `setPending(channelKey(...))`,
  // which is what the pre-CP17 compose.ts:210 workaround used to do
  // optimistically. Closes the CLAUDE.md "cic NEVER originates state"
  // hard-invariant violation.
  describe("window_pending event (CP17)", () => {
    it("calls setPending with channelKey(network, channel) on window_pending", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "window_pending",
        network: "freenode",
        channel: "#italia",
        state: "pending",
      });
      expect(ws.setPending).toHaveBeenCalledWith(channelKey("freenode", "#italia"));
    });

    it("does NOT call setPending for unrelated events", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({ kind: "channels_changed" });
      expect(ws.setPending).not.toHaveBeenCalled();
    });
  });

  // #78 — inbound INVITE to a not-joined channel. Server's apply_effects
  // emits `kind: "window_invited"` on Topic.user/1 (same chicken-and-egg
  // user-topic origination as window_pending). userTopic.ts dispatcher
  // mirrors into `setInvited(channelKey(...))`, and subscribe.ts's
  // pre-subscribe loop joins the per-channel topic so the INVITE row
  // lands in the channel buffer.
  describe("window_invited event (#78)", () => {
    it("calls setInvited with channelKey(network, channel) + the inviter on window_invited", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "window_invited",
        network: "freenode",
        channel: "#random",
        state: "invited",
        inviter: "alice",
      });
      expect(ws.setInvited).toHaveBeenCalledWith(channelKey("freenode", "#random"), "alice");
    });

    // #1393d — these two tests used to assert the OPPOSITE, and they are the
    // record of what the ruling reversed.
    //
    // #902 read the missing `inviter` as a newer cic meeting an older BEAM
    // and degraded to `"*"`, the sentinel the SERVER emits for a prefix-less
    // INVITE. Two things were wrong with that. `inviter` is a plain
    // `String.t()` in `window_invited_payload/0` and the emitter always
    // fills it, so no grappa omits it; and `"*"` is a value with a MEANING —
    // "the INVITE carried no prefix" — so minting it locally tells the user
    // a fact about the invite that nobody on the wire ever stated.
    //
    // The `inviter: 42` case was never covered by that reasoning at all: the
    // comment spoke of absence and the guard swallowed a present number too.
    it("drops a window_invited payload with NO inviter instead of minting the sentinel", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "window_invited",
        network: "freenode",
        channel: "#random",
        state: "invited",
      });
      expect(ws.setInvited).not.toHaveBeenCalled();
    });

    it("drops a window_invited payload whose inviter is present but not a string", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "window_invited",
        network: "freenode",
        channel: "#random",
        state: "invited",
        inviter: 42,
      });
      expect(ws.setInvited).not.toHaveBeenCalled();
    });

    // The server's own anonymous-sender sentinel still arrives as data and
    // must still render — what changed is that cic no longer INVENTS it.
    it("still accepts the sentinel when the SERVER is the one that sent it", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "window_invited",
        network: "freenode",
        channel: "#random",
        state: "invited",
        inviter: "*",
      });
      expect(ws.setInvited).toHaveBeenCalledWith(channelKey("freenode", "#random"), "*");
    });

    it("drops a window_invited payload missing `channel` (no setInvited call)", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "window_invited",
        network: "freenode",
        state: "invited",
      });
      expect(ws.setInvited).not.toHaveBeenCalled();
    });
  });

  // #976 — the REFUSAL, fanned out on the user topic so it reaches every
  // device: the `:invited` state is per-session, so a decline taken on the
  // phone has to clear the laptop's banner too, or the laptop re-shows the
  // invite on its next reload.
  describe("window_invite_declined event (#976)", () => {
    it("drops the window with forceParted(channelKey(network, channel))", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "window_invite_declined",
        network: "freenode",
        channel: "#random",
      });
      expect(ws.forceParted).toHaveBeenCalledWith(channelKey("freenode", "#random"));
    });

    // `forceParted`, not `setParted`: the #495 stale-echo guard makes
    // `setParted` a no-op on a "pending" key, and a decline that names a
    // window must clear it regardless of what the operator started elsewhere.
    it("does not route the decline through the part-echo setter", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "window_invite_declined",
        network: "freenode",
        channel: "#random",
      });
      expect(ws.setInvited).not.toHaveBeenCalled();
      expect(ws.setJoined).not.toHaveBeenCalled();
    });

    it("drops a payload missing `channel` rather than clearing an unnamed window", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "window_invite_declined",
        network: "freenode",
      });
      expect(ws.forceParted).not.toHaveBeenCalled();
    });
  });

  // F1 (visitor-parity-and-nickserv 2026-05-15) — typed window-state
  // terminal events on user-topic. Server-side
  // `Session.Server.broadcast_window_state/2` moved the broadcast off
  // the per-channel topic to close the subscribe-then-broadcast race
  // documented at `cp15-b6-pending-to-failed-invite-only.spec.ts` flake.
  // userTopic.ts dispatcher routes to the same `setJoined/setFailed/
  // setKicked` setters subscribe.ts uses for the cold-WS-reconnect
  // snapshot path; both paths are last-write-wins idempotent.
  describe("F1 window-state terminal events on user-topic", () => {
    it("calls setJoined with channelKey on `joined` payload", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "joined",
        network: "freenode",
        channel: "#italia",
        state: "joined",
      });
      expect(ws.setJoined).toHaveBeenCalledWith(channelKey("freenode", "#italia"));
    });

    it("calls setFailed with channelKey + reason + numeric on `join_failed` payload", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "join_failed",
        network: "freenode",
        channel: "#secret",
        state: "failed",
        reason: "Cannot join channel (+i)",
        numeric: 473,
      });
      expect(ws.setFailed).toHaveBeenCalledWith(
        channelKey("freenode", "#secret"),
        "Cannot join channel (+i)",
        473,
      );
    });

    it("calls setFailed with null reason when payload reason is null", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "join_failed",
        network: "freenode",
        channel: "#secret",
        state: "failed",
        reason: null,
        numeric: 471,
      });
      expect(ws.setFailed).toHaveBeenCalledWith(channelKey("freenode", "#secret"), null, 471);
    });

    it("calls setKicked with channelKey + by + reason on `kicked` payload", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "kicked",
        network: "freenode",
        channel: "#italia",
        state: "kicked",
        by: "alice",
        reason: "behave",
      });
      expect(ws.setKicked).toHaveBeenCalledWith(
        channelKey("freenode", "#italia"),
        "alice",
        "behave",
      );
    });

    it("calls setKicked with null reason when payload reason is null", async () => {
      const ws = await import("../lib/windowState");
      const { channelKey } = await import("../lib/channelKey");
      channelMock.fireEvent({
        kind: "kicked",
        network: "freenode",
        channel: "#italia",
        state: "kicked",
        by: "alice",
        reason: null,
      });
      expect(ws.setKicked).toHaveBeenCalledWith(channelKey("freenode", "#italia"), "alice", null);
    });

    it("drops `joined` payload missing channel (narrowUserEvent rejects)", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "joined",
        network: "freenode",
        state: "joined",
      });
      expect(ws.setJoined).not.toHaveBeenCalled();
    });

    // #200/#125 invariant, re-asserted for #244: the WS window-state
    // terminal events NEVER originate selection. #244 makes the DirectoryPane
    // TAP foreground the joined channel — but focus originates from the user's
    // tap gesture, NOT from the join COMPLETING. If these WS arms called
    // setSelectedChannel, an automatic re-join (reconnect auto-rejoin, cross-
    // device broadcast) would steal focus — the exact regression #244 must
    // avoid. This guards the boundary.
    it("`joined` payload does NOT originate selection (auto-rejoin no-steal, #200/#244)", async () => {
      const sel = await import("../lib/selection");
      channelMock.fireEvent({
        kind: "joined",
        network: "freenode",
        channel: "#italia",
        state: "joined",
      });
      expect(sel.setSelectedChannel).not.toHaveBeenCalled();
    });

    it("`window_pending` payload does NOT originate selection (auto-rejoin no-steal, #200/#244)", async () => {
      const sel = await import("../lib/selection");
      channelMock.fireEvent({
        kind: "window_pending",
        network: "freenode",
        channel: "#italia",
        state: "pending",
      });
      expect(sel.setSelectedChannel).not.toHaveBeenCalled();
    });

    it("drops `join_failed` payload with non-number numeric (narrowUserEvent rejects)", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "join_failed",
        network: "freenode",
        channel: "#secret",
        state: "failed",
        reason: "x",
        numeric: "473",
      });
      expect(ws.setFailed).not.toHaveBeenCalled();
    });

    it("drops `kicked` payload with wrong state literal (narrowUserEvent rejects)", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "kicked",
        network: "freenode",
        channel: "#italia",
        state: "joined",
        by: "alice",
        reason: null,
      });
      expect(ws.setKicked).not.toHaveBeenCalled();
    });
  });

  // Codebase audit cic M1 — runtime narrowing of WireUserEvent. The
  // pre-fix `as WireUserEvent` cast trusted the server unconditionally:
  // a malformed payload (kind valid but required field missing or
  // wrong-typed) would let the dispatch arm read `undefined` from the
  // payload and either crash or silently corrupt state. Post-fix the
  // dispatcher gates on a runtime predicate that re-validates the
  // shape per arm before narrowing — malformed payloads are dropped.
  describe("WireUserEvent runtime narrowing (cic M1)", () => {
    it("drops away_confirmed payload missing `network` (no setAwayState call)", async () => {
      const away = await import("../lib/awayStatus");
      // Server bug or proxy mangling: `kind` valid but `network` missing.
      // Pre-fix: setAwayState(undefined, ...) — boom. Post-fix: dropped.
      channelMock.fireEvent({
        kind: "away_confirmed",
        state: "away",
      });
      expect(away.setAwayState).not.toHaveBeenCalled();
    });

    it("drops own_nick_changed payload missing `network_id` (no mutateNetworkNick call)", async () => {
      const networks = await import("../lib/networks");
      channelMock.fireEvent({
        kind: "own_nick_changed",
        nick: "vjt-grappa",
      });
      expect(networks.mutateNetworkNick).not.toHaveBeenCalled();
    });

    it("drops window_pending payload missing `channel` (no setPending call)", async () => {
      const ws = await import("../lib/windowState");
      channelMock.fireEvent({
        kind: "window_pending",
        network: "freenode",
        state: "pending",
      });
      expect(ws.setPending).not.toHaveBeenCalled();
    });
  });

  // #188 / #268 — clear-on-away lifecycle. `away_confirmed` still drives the
  // [away] badge (setAwayState), but it NO LONGER clears the mentions bundle.
  // `away_confirmed` is emitted only on the upstream 305/306 numeric echo, a
  // different-latency channel than the SYNCHRONOUS return-from-away
  // `mentions_bundle` broadcast — so under bahamut fake-lag a going-away's
  // delayed 306 could reorder AFTER a subsequent return's bundle and wipe it
  // ("0 messages in 0 channels" flake). The clear now lives in compose.ts's
  // `/away` (set) handler, causally ordered with the user's own commands. This
  // arm's ONLY mentions-side responsibility is: never touch the bundle.
  describe("away_confirmed no longer clears the mentions bundle (#268)", () => {
    it("does NOT clear the mentions bundle when state flips to away", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "away_confirmed",
        network: "azzurra",
        state: "away",
      });
      expect(mw.clearMentionsBundle).not.toHaveBeenCalled();
    });

    it("does NOT clear the mentions bundle when state is present (return path)", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "away_confirmed",
        network: "azzurra",
        state: "present",
      });
      expect(mw.clearMentionsBundle).not.toHaveBeenCalled();
    });

    it("still drives the [away] badge — setAwayState(true) on away, (false) on present", async () => {
      const away = await import("../lib/awayStatus");
      channelMock.fireEvent({ kind: "away_confirmed", network: "azzurra", state: "away" });
      expect(away.setAwayState).toHaveBeenCalledWith("azzurra", true);
      channelMock.fireEvent({ kind: "away_confirmed", network: "azzurra", state: "present" });
      expect(away.setAwayState).toHaveBeenCalledWith("azzurra", false);
    });
  });

  // #100 — connection_progress dispatch: the transient reconnect badge
  // signal flips reconnectingByNetwork via setReconnecting. "connecting"
  // → true (badge shows); "connected" → false (badge clears).
  describe("connection_progress arm (#100)", () => {
    it("sets reconnecting=true on state connecting", async () => {
      const rs = await import("../lib/reconnectingStatus");
      channelMock.fireEvent({
        kind: "connection_progress",
        network: "bahamut-test",
        state: "connecting",
      });
      expect(rs.setReconnecting).toHaveBeenCalledWith("bahamut-test", true);
    });

    it("sets reconnecting=false on state connected", async () => {
      const rs = await import("../lib/reconnectingStatus");
      channelMock.fireEvent({
        kind: "connection_progress",
        network: "bahamut-test",
        state: "connected",
      });
      expect(rs.setReconnecting).toHaveBeenCalledWith("bahamut-test", false);
    });

    // #248 — a fresh connection attempt invalidates any pending /lusers
    // request: the imminent registration welcome burst is unsolicited and
    // must not consume a stale flag left by a /lusers issued on a prior
    // (now-dead) session.
    it("clears the solicited lusers flag on state connecting", async () => {
      const lb = await import("../lib/lusersBundle");
      channelMock.fireEvent({
        kind: "connection_progress",
        network: "bahamut-test",
        state: "connecting",
      });
      expect(lb.clearLusersRequested).toHaveBeenCalledWith("bahamut-test");
    });

    it("does NOT clear the lusers flag on state connected (only the connecting edge)", async () => {
      const lb = await import("../lib/lusersBundle");
      channelMock.fireEvent({
        kind: "connection_progress",
        network: "bahamut-test",
        state: "connected",
      });
      expect(lb.clearLusersRequested).not.toHaveBeenCalled();
    });

    // #474 B — the LIVE `connection` facts (dialled server / TLS / +r) reach
    // the store ONLY via a full GET /networks. "connected" (001 RPL_WELCOME)
    // is the first moment the peer is captured, so the arm refetches to fill
    // the server-window rail card. Without this the card is blank exactly
    // after a runtime reconnect (the #550 case) until a page reload, because
    // the connection_state_changed refetch already fired pre-peer-capture.
    it("refetches /networks on state connected (fills #474 B connection facts)", async () => {
      const nw = await import("../lib/networks");
      channelMock.fireEvent({
        kind: "connection_progress",
        network: "bahamut-test",
        state: "connected",
      });
      expect(nw.refetchNetworks).toHaveBeenCalled();
    });

    it("does NOT refetch /networks on state connecting (peer not yet up)", async () => {
      const nw = await import("../lib/networks");
      channelMock.fireEvent({
        kind: "connection_progress",
        network: "bahamut-test",
        state: "connecting",
      });
      expect(nw.refetchNetworks).not.toHaveBeenCalled();
    });

    it("drops payload with an unknown state (no setReconnecting call)", async () => {
      const rs = await import("../lib/reconnectingStatus");
      channelMock.fireEvent({
        kind: "connection_progress",
        network: "bahamut-test",
        state: "parked",
      });
      expect(rs.setReconnecting).not.toHaveBeenCalled();
    });

    it("drops payload missing network (no setReconnecting call)", async () => {
      const rs = await import("../lib/reconnectingStatus");
      channelMock.fireEvent({ kind: "connection_progress", state: "connecting" });
      expect(rs.setReconnecting).not.toHaveBeenCalled();
    });

    // #100 — a reconnect that ends terminally (k-line → :failed) or is
    // operator-parked (:parked) never emits connection_progress "connected",
    // so the badge would stay stuck. The connection_state_changed arm clears
    // it on those settled non-connecting states.
    it("clears reconnecting when connection_state_changed → failed", async () => {
      const rs = await import("../lib/reconnectingStatus");
      channelMock.fireEvent(connectionStateChanged("bahamut-test", "failed"));
      expect(rs.setReconnecting).toHaveBeenCalledWith("bahamut-test", false);
    });

    it("clears reconnecting when connection_state_changed → parked", async () => {
      const rs = await import("../lib/reconnectingStatus");
      channelMock.fireEvent(connectionStateChanged("bahamut-test", "parked"));
      expect(rs.setReconnecting).toHaveBeenCalledWith("bahamut-test", false);
    });

    it("does NOT clear reconnecting when connection_state_changed → connected", async () => {
      const rs = await import("../lib/reconnectingStatus");
      channelMock.fireEvent(connectionStateChanged("bahamut-test", "connected"));
      expect(rs.setReconnecting).not.toHaveBeenCalled();
    });

    // issue 2059 — the wiring half of the park-redirect cure. The behaviour
    // half is measured over the real stores in
    // `reconnectBounceRedirect.test.ts`; what can only be checked HERE, where
    // selection is a mock, is that the dispatcher actually hands the
    // transition over — and hands over the EVENT's `to`, not something
    // re-read from a store that may not have caught up yet. Without this the
    // cure could be silently unplugged and only an e2e run would notice.
    it("hands connection_state_changed to selection with the event's own slug and target state", async () => {
      const sel = await import("../lib/selection");
      channelMock.fireEvent(connectionStateChanged("bahamut-test", "parked"));
      expect(sel.noteConnectionState).toHaveBeenCalledWith("bahamut-test", "parked");
    });

    it("hands over the unpark leg too, so a bounce is two transitions and not one", async () => {
      // The park leg alone would satisfy the arm above while still losing
      // half of `/reconnect`: the observer needs the return to `connected`
      // recorded, or the NEXT park of the same network reads `curr === prev`
      // and is dropped.
      const sel = await import("../lib/selection");
      channelMock.fireEvent(connectionStateChanged("bahamut-test", "parked"));
      channelMock.fireEvent(connectionStateChanged("bahamut-test", "connected"));
      expect(sel.noteConnectionState).toHaveBeenNthCalledWith(1, "bahamut-test", "parked");
      expect(sel.noteConnectionState).toHaveBeenNthCalledWith(2, "bahamut-test", "connected");
    });

    // #410 LOCK — an off-contract connection_state drops the whole
    // connection_state_changed payload: `isConnectionState` (folded onto the
    // generated NETWORKS_CREDENTIAL_CONNECTION_STATE const) rejects it,
    // narrowUserEvent returns null, and the arm never runs. Uses a would-be
    // reconnecting-clearing state ("failed") mutated to "bogus", so a
    // forked/loosened set would call setReconnecting — this pins the drop.
    it("drops connection_state_changed with an unknown connection_state", async () => {
      const rs = await import("../lib/reconnectingStatus");
      const valid = connectionStateChanged("bahamut-test", "failed");
      channelMock.fireEvent({
        ...valid,
        to: "bogus",
        network: { ...valid.network, connection_state: "bogus" },
      });
      expect(rs.setReconnecting).not.toHaveBeenCalled();
    });
  });

  // CP23 S4 B5 — bundle_hash dispatch.
  describe("bundle_hash arm", () => {
    it("calls setServerBundleHash with the pushed hash", async () => {
      const bh = await import("../lib/bundleHash");
      channelMock.fireEvent({ kind: "bundle_hash", hash: "RvD22cM9" });
      expect(bh.setServerBundleHash).toHaveBeenCalledWith("RvD22cM9");
    });

    it("dispatches the advertised version alongside the hash (#292)", async () => {
      const bh = await import("../lib/bundleHash");
      channelMock.fireEvent({ kind: "bundle_hash", hash: "RvD22cM9", version: "1.2.4" });
      expect(bh.setServerBundleHash).toHaveBeenCalledWith("RvD22cM9");
      expect(bh.setServerBundleVersion).toHaveBeenCalledWith("1.2.4");
    });

    it("normalises an absent version to null (#292 — hash-only wire)", async () => {
      const bh = await import("../lib/bundleHash");
      channelMock.fireEvent({ kind: "bundle_hash", hash: "RvD22cM9" });
      expect(bh.setServerBundleVersion).toHaveBeenCalledWith(null);
    });

    it("drops bundle_hash with empty hash (no setServerBundleHash call)", async () => {
      const bh = await import("../lib/bundleHash");
      channelMock.fireEvent({ kind: "bundle_hash", hash: "" });
      expect(bh.setServerBundleHash).not.toHaveBeenCalled();
    });

    it("drops bundle_hash with missing hash (no setServerBundleHash call)", async () => {
      const bh = await import("../lib/bundleHash");
      channelMock.fireEvent({ kind: "bundle_hash" });
      expect(bh.setServerBundleHash).not.toHaveBeenCalled();
    });
  });

  // #201 — the duration ceiling rides the existing settings push. The
  // narrowing for it is deliberately LENIENT (degrade, don't drop)
  // while the byte caps stay strict; these pin both halves.
  describe("server_settings_changed arm — video duration cap (#201)", () => {
    const uploadWire = (extra: Record<string, unknown>): Record<string, unknown> => ({
      active_host: "embedded",
      image_per_file_cap_bytes: 1,
      video_per_file_cap_bytes: 2,
      document_per_file_cap_bytes: 3,
      audio_per_file_cap_bytes: 4,
      global_cap_bytes: 5,
      ...extra,
    });

    afterEach(async () => {
      const ss = await import("../lib/serverSettings");
      ss.setServerSettings(null);
    });

    it("carries the server's value into the store", async () => {
      const ss = await import("../lib/serverSettings");
      channelMock.fireEvent({
        kind: "server_settings_changed",
        upload: uploadWire({ video_max_duration_seconds: 45 }),
        http_host_aliases: [],
      });
      expect(ss.serverSettings()?.uploadVideoMaxDurationSeconds).toBe(45);
    });

    it("degrades an ABSENT value to the 120s fallback and still applies the rest", async () => {
      // A pre-#201 server omits the field. Dropping the push here would
      // strand the byte caps too — the additive-only wire contract.
      const ss = await import("../lib/serverSettings");
      channelMock.fireEvent({
        kind: "server_settings_changed",
        upload: uploadWire({}),
        http_host_aliases: [],
      });
      const view = ss.serverSettings();
      expect(view?.uploadVideoMaxDurationSeconds).toBe(120);
      expect(view?.uploadPerFileCapBytes.video).toBe(2);
    });

    it("degrades a malformed value to the fallback, still applying the rest", async () => {
      const ss = await import("../lib/serverSettings");
      channelMock.fireEvent({
        kind: "server_settings_changed",
        upload: uploadWire({ video_max_duration_seconds: -5 }),
        http_host_aliases: [],
      });
      const view = ss.serverSettings();
      expect(view?.uploadVideoMaxDurationSeconds).toBe(120);
      expect(view?.uploadPerFileCapBytes.video).toBe(2);
    });

    it("a malformed BYTE cap still drops the whole push (strictness unchanged)", async () => {
      const ss = await import("../lib/serverSettings");
      channelMock.fireEvent({
        kind: "server_settings_changed",
        upload: uploadWire({ video_max_duration_seconds: 45 }),
        http_host_aliases: [],
      });
      expect(ss.serverSettings()?.uploadVideoMaxDurationSeconds).toBe(45);

      channelMock.fireEvent({
        kind: "server_settings_changed",
        upload: uploadWire({ video_max_duration_seconds: 99, global_cap_bytes: 0 }),
        http_host_aliases: [],
      });
      // Dropped: the store still holds the previous, valid push.
      expect(ss.serverSettings()?.uploadVideoMaxDurationSeconds).toBe(45);
    });
  });

  // issue 2359 — the auto-away site default rides the same push, lenient
  // like the duration cap: a pre-39 server omits it, and dropping the push
  // over it would strand every upload knob.
  describe("server_settings_changed arm — auto-away site default (issue 2359)", () => {
    const uploadWire = {
      active_host: "embedded",
      image_per_file_cap_bytes: 1,
      video_per_file_cap_bytes: 2,
      document_per_file_cap_bytes: 3,
      audio_per_file_cap_bytes: 4,
      global_cap_bytes: 5,
    };

    afterEach(async () => {
      const ss = await import("../lib/serverSettings");
      ss.setServerSettings(null);
    });

    it("carries the server's value into the store, 0 = off included", async () => {
      const ss = await import("../lib/serverSettings");
      channelMock.fireEvent({
        kind: "server_settings_changed",
        upload: uploadWire,
        auto_away: { default_debounce_seconds: 1800 },
        http_host_aliases: [],
      });
      expect(ss.serverSettings()?.autoAwayDefaultSeconds).toBe(1800);

      channelMock.fireEvent({
        kind: "server_settings_changed",
        upload: uploadWire,
        auto_away: { default_debounce_seconds: 0 },
        http_host_aliases: [],
      });
      expect(ss.serverSettings()?.autoAwayDefaultSeconds).toBe(0);
    });

    it("an absent or malformed value reads null and the rest still applies", async () => {
      const ss = await import("../lib/serverSettings");
      for (const autoAway of [undefined, null, { default_debounce_seconds: -1 }, "600"]) {
        channelMock.fireEvent({
          kind: "server_settings_changed",
          upload: uploadWire,
          ...(autoAway === undefined ? {} : { auto_away: autoAway }),
          http_host_aliases: [],
        });
        const view = ss.serverSettings();
        expect(view?.autoAwayDefaultSeconds).toBeNull();
        expect(view?.uploadPerFileCapBytes.video).toBe(2);
      }
    });
  });

  // issue 2175 — the two per-subject ceilings ride the same settings
  // push. Narrowed LENIENTLY like the duration cap above, but with a
  // fallback taken from the payload (`global_cap_bytes`) rather than a
  // compile-time constant, because that is what a pre-2175 server would
  // itself have enforced. Asserted on `narrowUserEvent` directly: the
  // store discards both fields (no cic consumer), so only the narrower's
  // own output can show what it did with them.
  describe("server_settings_changed arm — per-subject ceilings (issue 2175)", () => {
    const uploadWire = (extra: Record<string, unknown>): Record<string, unknown> => ({
      active_host: "embedded",
      image_per_file_cap_bytes: 1,
      video_per_file_cap_bytes: 2,
      document_per_file_cap_bytes: 3,
      audio_per_file_cap_bytes: 4,
      global_cap_bytes: 5000,
      video_max_duration_seconds: 90,
      ...extra,
    });

    const narrowedUpload = async (
      upload: Record<string, unknown>,
    ): Promise<Record<string, unknown> | undefined> => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const out = narrowUserEvent({
        kind: "server_settings_changed",
        upload,
        http_host_aliases: [],
      }) as { upload?: Record<string, unknown> } | null;
      return out?.upload;
    };

    afterEach(async () => {
      const ss = await import("../lib/serverSettings");
      ss.setServerSettings(null);
    });

    it("carries the server's two ceilings through untouched", async () => {
      const up = await narrowedUpload(
        uploadWire({ per_user_cap_bytes: 900, per_visitor_cap_bytes: 100 }),
      );
      expect(up?.per_user_cap_bytes).toBe(900);
      expect(up?.per_visitor_cap_bytes).toBe(100);
    });

    it("degrades ABSENT ceilings to global_cap_bytes, the pre-2175 answer", async () => {
      // A pre-2175 server omits both keys. Dropping the push here would
      // strand active_host and every byte cap — the additive-only wire
      // contract, and the alternative cure (requiring the field) would
      // oblige MIN_SERVER_PROTOCOL_VERSION up to 26.
      const up = await narrowedUpload(uploadWire({}));
      expect(up?.per_user_cap_bytes).toBe(5000);
      expect(up?.per_visitor_cap_bytes).toBe(5000);
    });

    it("still applies the rest of the push when both ceilings are absent", async () => {
      const ss = await import("../lib/serverSettings");
      channelMock.fireEvent({
        kind: "server_settings_changed",
        upload: uploadWire({}),
        http_host_aliases: [],
      });
      const view = ss.serverSettings();
      expect(view?.uploadPerFileCapBytes.video).toBe(2);
      expect(view?.uploadGlobalCapBytes).toBe(5000);
    });

    it("degrades a malformed ceiling to global_cap_bytes, per field", async () => {
      // Zero and negative are not ceilings, they are values that would
      // refuse every upload. Per-field: one bad ceiling must not drag
      // the other off the server's real number.
      const up = await narrowedUpload(
        uploadWire({ per_user_cap_bytes: 0, per_visitor_cap_bytes: 100 }),
      );
      expect(up?.per_user_cap_bytes).toBe(5000);
      expect(up?.per_visitor_cap_bytes).toBe(100);

      const up2 = await narrowedUpload(
        uploadWire({ per_user_cap_bytes: 900, per_visitor_cap_bytes: "100" }),
      );
      expect(up2?.per_user_cap_bytes).toBe(900);
      expect(up2?.per_visitor_cap_bytes).toBe(5000);
    });

    it("a malformed BYTE cap still drops the whole push, ceilings notwithstanding", async () => {
      const up = await narrowedUpload(
        uploadWire({ global_cap_bytes: 0, per_user_cap_bytes: 900, per_visitor_cap_bytes: 100 }),
      );
      expect(up).toBeUndefined();
    });
  });

  // P-0b — peer_away dispatch.
  describe("peer_away arm", () => {
    it("calls setPeerAway with (network, peer, message)", async () => {
      const pa = await import("../lib/peerAway");
      channelMock.fireEvent({
        kind: "peer_away",
        network: "azzurra",
        peer: "alice",
        message: "Gone fishing",
      });
      expect(pa.setPeerAway).toHaveBeenCalledWith("azzurra", "alice", "Gone fishing");
    });

    it("drops peer_away missing `peer` (no setPeerAway call)", async () => {
      const pa = await import("../lib/peerAway");
      channelMock.fireEvent({
        kind: "peer_away",
        network: "azzurra",
        message: "Gone fishing",
      });
      expect(pa.setPeerAway).not.toHaveBeenCalled();
    });

    it("drops peer_away with non-string `message` (no setPeerAway call)", async () => {
      const pa = await import("../lib/peerAway");
      channelMock.fireEvent({
        kind: "peer_away",
        network: "azzurra",
        peer: "alice",
        message: 42,
      });
      expect(pa.setPeerAway).not.toHaveBeenCalled();
    });
  });

  describe("lusers_bundle arm (P-0d)", () => {
    it("calls applyLusersBundle with (network, snapshot) — snapshot omits kind + network", async () => {
      const lb = await import("../lib/lusersBundle");
      channelMock.fireEvent({
        kind: "lusers_bundle",
        network: "azzurra",
        total_users: 1234,
        invisible: 56,
        servers: 3,
        operators: 7,
        unknown_connections: 2,
        channels_formed: 89,
        local_clients: 100,
        local_servers: 1,
        current_local: 100,
        max_local: 200,
        current_global: 1234,
        max_global: 5000,
      });
      expect(lb.applyLusersBundle).toHaveBeenCalledWith("azzurra", {
        total_users: 1234,
        invisible: 56,
        servers: 3,
        operators: 7,
        unknown_connections: 2,
        channels_formed: 89,
        local_clients: 100,
        local_servers: 1,
        current_local: 100,
        max_local: 200,
        current_global: 1234,
        max_global: 5000,
      });
    });

    it("accepts null fields (graceful degradation for partial bundles)", async () => {
      const lb = await import("../lib/lusersBundle");
      channelMock.fireEvent({
        kind: "lusers_bundle",
        network: "azzurra",
        total_users: 42,
        invisible: null,
        servers: null,
        operators: null,
        unknown_connections: null,
        channels_formed: null,
        local_clients: null,
        local_servers: null,
        current_local: null,
        max_local: null,
        current_global: null,
        max_global: null,
      });
      expect(lb.applyLusersBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ total_users: 42, invisible: null, max_global: null }),
      );
    });

    it("drops payload missing `network` (no applyLusersBundle call)", async () => {
      const lb = await import("../lib/lusersBundle");
      channelMock.fireEvent({
        kind: "lusers_bundle",
        total_users: 42,
      });
      expect(lb.applyLusersBundle).not.toHaveBeenCalled();
    });
  });

  describe("server_reply arm (#127)", () => {
    it("calls setServerReply with (network, reply) — reply keeps source + lines, drops kind", async () => {
      const srm = await import("../lib/serverReplyModal");
      channelMock.fireEvent({
        kind: "server_reply",
        network: "azzurra",
        source: "motd",
        lines: ["- Welcome -", "line two"],
      });
      expect(srm.setServerReply).toHaveBeenCalledWith("azzurra", {
        network: "azzurra",
        source: "motd",
        lines: ["- Welcome -", "line two"],
      });
    });

    it("accepts an empty line list (422 no-MOTD)", async () => {
      const srm = await import("../lib/serverReplyModal");
      channelMock.fireEvent({
        kind: "server_reply",
        network: "azzurra",
        source: "info",
        lines: [],
      });
      expect(srm.setServerReply).toHaveBeenCalledWith("azzurra", {
        network: "azzurra",
        source: "info",
        lines: [],
      });
    });

    // #992 — /admin is the fourth source. RED before the fix: the arm
    // hardcoded a three-way `!==` chain instead of reading the
    // SESSION_WIRE_SERVER_REPLY_SOURCE SSOT, so a legitimate admin reply
    // was dropped as "unknown source" and the modal never opened.
    it("accepts source 'admin' (#992)", async () => {
      const srm = await import("../lib/serverReplyModal");
      channelMock.fireEvent({
        kind: "server_reply",
        network: "azzurra",
        source: "admin",
        lines: ["Administrative info about irc.azzurra.chat", "vjt"],
      });
      expect(srm.setServerReply).toHaveBeenCalledWith("azzurra", {
        network: "azzurra",
        source: "admin",
        lines: ["Administrative info about irc.azzurra.chat", "vjt"],
      });
    });

    it("drops a payload with an unknown source (no setServerReply call)", async () => {
      const srm = await import("../lib/serverReplyModal");
      channelMock.fireEvent({
        kind: "server_reply",
        network: "azzurra",
        source: "stats",
        lines: ["x"],
      });
      expect(srm.setServerReply).not.toHaveBeenCalled();
    });

    it("drops a payload whose lines contain a non-string (no setServerReply call)", async () => {
      const srm = await import("../lib/serverReplyModal");
      channelMock.fireEvent({
        kind: "server_reply",
        network: "azzurra",
        source: "motd",
        lines: ["ok", 42],
      });
      expect(srm.setServerReply).not.toHaveBeenCalled();
    });
  });

  describe("whowas_bundle arm (P-0c)", () => {
    it("calls setWhowasBundle with the bundle (kind stripped) on success path", async () => {
      const wc = await import("../lib/whowasCard");
      channelMock.fireEvent({
        kind: "whowas_bundle",
        network: "azzurra",
        target: "alice",
        user: "alice_u",
        host: "alice.host",
        realname: "Alice Liddell",
        server: "irc.test.org",
        logoff_time: "Mon May 13 12:34:56 2026",
        not_found: false,
      });
      expect(wc.setWhowasBundle).toHaveBeenCalledWith("azzurra", {
        network: "azzurra",
        target: "alice",
        user: "alice_u",
        host: "alice.host",
        realname: "Alice Liddell",
        server: "irc.test.org",
        logoff_time: "Mon May 13 12:34:56 2026",
        not_found: false,
      });
    });

    it("accepts not_found: true with all historical fields nil (406 case)", async () => {
      const wc = await import("../lib/whowasCard");
      channelMock.fireEvent({
        kind: "whowas_bundle",
        network: "azzurra",
        target: "ghost",
        user: null,
        host: null,
        realname: null,
        server: null,
        logoff_time: null,
        not_found: true,
      });
      expect(wc.setWhowasBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ target: "ghost", not_found: true, user: null }),
      );
    });

    it("drops payload missing `not_found` boolean (no setWhowasBundle call)", async () => {
      const wc = await import("../lib/whowasCard");
      channelMock.fireEvent({
        kind: "whowas_bundle",
        network: "azzurra",
        target: "alice",
        user: null,
        host: null,
        realname: null,
        server: null,
        logoff_time: null,
      });
      expect(wc.setWhowasBundle).not.toHaveBeenCalled();
    });

    it("drops payload with non-string user (type mismatch)", async () => {
      const wc = await import("../lib/whowasCard");
      channelMock.fireEvent({
        kind: "whowas_bundle",
        network: "azzurra",
        target: "alice",
        user: 42,
        host: null,
        realname: null,
        server: null,
        logoff_time: null,
        not_found: false,
      });
      expect(wc.setWhowasBundle).not.toHaveBeenCalled();
    });
  });

  describe("banlist_bundle arm (#376)", () => {
    it("calls setBanlistBundle with the bundle (kind stripped) on success path", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#test",
        mode: "b",
        entries: [
          { mask: "*!*@banned.host", setter: "op!u@h", set_ts: "1784572878" },
          { mask: "evil!*@spam.net", setter: "mod!u@h", set_ts: "1784564620" },
        ],
      });
      expect(bc.setBanlistBundle).toHaveBeenCalledWith("azzurra", {
        network: "azzurra",
        channel: "#test",
        mode: "b",
        entries: [
          { mask: "*!*@banned.host", setter: "op!u@h", set_ts: "1784572878" },
          { mask: "evil!*@spam.net", setter: "mod!u@h", set_ts: "1784564620" },
        ],
      });
    });

    // #1251 — the letter travels with the bundle: without it the modal would
    // render solanum's quiet list under a "Bans" heading.
    it("carries the mode letter through to the store", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#test",
        mode: "z",
        entries: [{ mask: "*!*@rogue", setter: "op", set_ts: "1" }],
      });
      expect(bc.setBanlistBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ mode: "z" }),
      );
    });

    it("accepts empty entries (channel with no bans)", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#empty",
        mode: "b",
        entries: [],
      });
      expect(bc.setBanlistBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ channel: "#empty", entries: [] }),
      );
    });

    it("accepts an entry with nil setter/set_ts (older ircd shape)", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#old",
        mode: "b",
        entries: [{ mask: "*!*@old.host", setter: null, set_ts: null }],
      });
      expect(bc.setBanlistBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({
          entries: [{ mask: "*!*@old.host", setter: null, set_ts: null }],
        }),
      );
    });

    it("drops payload with non-array entries (type mismatch)", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#test",
        mode: "b",
        entries: "nope",
      });
      expect(bc.setBanlistBundle).not.toHaveBeenCalled();
    });

    it("drops the whole bundle when ANY entry element is malformed (missing mask)", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#test",
        mode: "b",
        entries: [
          { mask: "*!*@ok.host", setter: "op", set_ts: "111" },
          { setter: "op", set_ts: "222" },
        ],
      });
      expect(bc.setBanlistBundle).not.toHaveBeenCalled();
    });

    it("drops payload with non-string channel", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: 42,
        mode: "b",
        entries: [],
      });
      expect(bc.setBanlistBundle).not.toHaveBeenCalled();
    });

    // #1393d — the LAST of the three shapes, and the one the earlier slice
    // (5703d301) left open. `mode` is a plain required string in
    // `Grappa.Session.Wire.banlist_bundle_payload/0`, so a grappa running this
    // code CANNOT omit it: the only peer that could was one predating #1251,
    // and the protocol floor (`MIN_SERVER_PROTOCOL_VERSION`) is what tells the
    // user about that peer now — a silent coercion to "b" told them nothing and
    // rendered a possibly-wrong list under the "Bans" heading either way.
    // Distinct from the two below: this is ABSENCE, they are PRESENT-malformed.
    it("drops payload with no `mode` key at all (absence is no longer a vintage)", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#test",
        entries: [{ mask: "*!*@banned.host", setter: "op", set_ts: "1" }],
      });
      expect(bc.setBanlistBundle).not.toHaveBeenCalled();
    });

    // #1393 — a key that IS there carrying something other than a letter is
    // mangling, and coercing it to "b" renders whatever list arrived under the
    // "Bans" heading — the exact mis-attribution #1251 added the field to end.
    it("drops payload with a non-string `mode` (mangled, not an older server)", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#test",
        mode: 42,
        entries: [],
      });
      expect(bc.setBanlistBundle).not.toHaveBeenCalled();
    });

    // The VALUE axis, and the only axis on which `mode` and
    // `links_bundle.mask` still differ: `mask` is `String.t() | nil` and so
    // ACCEPTS an explicit null (a real value, meaning the bare full-mesh
    // request), while `mode` is non-nullable and a null is as impossible on
    // the wire as a number. On the KEY axis they are identical — both keys
    // are required and both absences now reject (#1393d).
    it("drops payload with a null `mode`", async () => {
      const bc = await import("../lib/banlistCard");
      channelMock.fireEvent({
        kind: "banlist_bundle",
        network: "azzurra",
        channel: "#test",
        mode: null,
        entries: [],
      });
      expect(bc.setBanlistBundle).not.toHaveBeenCalled();
    });
  });

  describe("invite_ack arm (P-0e + P-0f)", () => {
    it("calls appendInviteAck with (network, channel, peer)", async () => {
      const ia = await import("../lib/inviteAck");
      channelMock.fireEvent({
        kind: "invite_ack",
        network: "azzurra",
        channel: "#it-opers",
        peer: "grappa",
      });
      expect(ia.appendInviteAck).toHaveBeenCalledWith("azzurra", "#it-opers", "grappa");
    });

    it("drops payload missing `peer` (no appendInviteAck call)", async () => {
      const ia = await import("../lib/inviteAck");
      channelMock.fireEvent({
        kind: "invite_ack",
        network: "azzurra",
        channel: "#it-opers",
      });
      expect(ia.appendInviteAck).not.toHaveBeenCalled();
    });

    it("drops payload with non-string channel (no appendInviteAck call)", async () => {
      const ia = await import("../lib/inviteAck");
      channelMock.fireEvent({
        kind: "invite_ack",
        network: "azzurra",
        channel: 42,
        peer: "grappa",
      });
      expect(ia.appendInviteAck).not.toHaveBeenCalled();
    });
  });

  // no-silent-drops B6.10 HIGH-11 — per-element narrowers for bundle
  // arrays. Pre-fix the dispatcher only checked `Array.isArray()` for
  // `mentions_bundle.messages` and `whois_bundle.channels`. A single
  // malformed element would crash a downstream renderer that read a
  // missing field. Now per-element narrowing drops the whole bundle
  // on any element-shape failure.
  describe("mentions_bundle per-element narrowing (HIGH-11)", () => {
    const goodMessage = {
      server_time: 1_700_000_000,
      channel: "#italia",
      sender: "alice",
      body: "ping vjt",
      kind: "privmsg",
    };

    it("accepts a well-formed messages array", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [goodMessage],
      });
      expect(mw.setMentionsBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({
          messages: [goodMessage],
        }),
      );
    });

    it("accepts an empty messages array", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [],
      });
      expect(mw.setMentionsBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ messages: [] }),
      );
    });

    it("drops bundle when one message has wrong-typed `body`", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [goodMessage, { ...goodMessage, body: 42 }],
      });
      expect(mw.setMentionsBundle).not.toHaveBeenCalled();
    });

    it("drops bundle when one message is missing `sender`", async () => {
      const mw = await import("../lib/mentionsWindow");
      const broken = { ...goodMessage } as Partial<typeof goodMessage>;
      delete broken.sender;
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [broken],
      });
      expect(mw.setMentionsBundle).not.toHaveBeenCalled();
    });

    it("drops bundle when a message element is null", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [null],
      });
      expect(mw.setMentionsBundle).not.toHaveBeenCalled();
    });

    // issue 2419 — `truncated` reaches the store as the server sent it…
    it("carries truncated: true into the store", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [],
        truncated: true,
      });
      expect(mw.setMentionsBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ messages: [], truncated: true }),
      );
    });

    // …and its absence (a pre-41 server, which never truncated) as false.
    it("reads a bundle without truncated as not truncated", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [goodMessage],
      });
      expect(mw.setMentionsBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ truncated: false }),
      );
    });

    it("drops bundle when truncated is not a boolean", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [goodMessage],
        truncated: "yes",
      });
      expect(mw.setMentionsBundle).not.toHaveBeenCalled();
    });

    it("accepts body: null (away-period notice rows)", async () => {
      const mw = await import("../lib/mentionsWindow");
      channelMock.fireEvent({
        kind: "mentions_bundle",
        network: "azzurra",
        away_started_at: "2026-05-14T08:00:00Z",
        away_ended_at: "2026-05-14T09:00:00Z",
        away_reason: null,
        messages: [{ ...goodMessage, body: null }],
      });
      expect(mw.setMentionsBundle).toHaveBeenCalled();
    });
  });

  describe("whois_bundle per-element channels narrowing (HIGH-11)", () => {
    const baseBundle = {
      kind: "whois_bundle",
      network: "azzurra",
      target: "alice",
      user: "alice_u",
      host: "alice.host",
      realname: "Alice",
      server: "irc.test",
      server_info: "test",
      is_operator: false,
      // #367 — oper_text is REQUIRED by narrowUserEvent (nullable string,
      // same contract as server_info); a realistic bundle always carries it.
      oper_text: null,
      idle_seconds: 0,
      signon: 0,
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
      // #221 — solanum WHOIS-leg fields are REQUIRED by narrowUserEvent
      // (account/certfp nullable-string, secure boolean, secure_cipher
      // nullable-string). A realistic whois_bundle always carries them; a
      // mock missing them is dropped by the narrower (this predated the
      // fields being required — pre-existing test breakage fixed alongside
      // #221's secure_cipher add).
      account: null,
      secure: false,
      secure_cipher: null,
      certfp: null,
      // #1393d — and `extra_lines` joined that list. It is nullable, not
      // optional (`[whois_extra_line()] | nil`), and `reverse_extra_lines/1`
      // puts the key on the wire on every emit — so a mock without it is a
      // shape no grappa sends, and the narrower now says so.
      extra_lines: null,
    };

    it("accepts well-formed channels array", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({ ...baseBundle, channels: ["@#italia", "+#grappa"] });
      expect(wc.setWhoisBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ channels: ["@#italia", "+#grappa"] }),
      );
    });

    it("accepts channels: null (no /whois channel list)", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({ ...baseBundle, channels: null });
      expect(wc.setWhoisBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ channels: null }),
      );
    });

    it("drops bundle when channels has a non-string element", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({ ...baseBundle, channels: ["#italia", 42] });
      expect(wc.setWhoisBundle).not.toHaveBeenCalled();
    });

    it("#367 — preserves oper_text string through the narrower", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({
        ...baseBundle,
        channels: null,
        oper_text: "is a Services Administrator",
      });
      expect(wc.setWhoisBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ oper_text: "is a Services Administrator" }),
      );
    });

    it("#367 — drops bundle when oper_text is a non-string", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({ ...baseBundle, channels: null, oper_text: 42 });
      expect(wc.setWhoisBundle).not.toHaveBeenCalled();
    });

    it("drops bundle when channels has a null element", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({ ...baseBundle, channels: ["#italia", null] });
      expect(wc.setWhoisBundle).not.toHaveBeenCalled();
    });

    it("accepts empty channels array", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({ ...baseBundle, channels: [] });
      expect(wc.setWhoisBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({ channels: [] }),
      );
    });

    it("#221 — narrows account/secure/secure_cipher/certfp through to the bundle", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({
        ...baseBundle,
        channels: null,
        account: "AliceAccount",
        secure: true,
        secure_cipher: "TLSv1.3, TLS_AES_256_GCM_SHA384",
        certfp: "deadbeefcafef00d",
      });
      expect(wc.setWhoisBundle).toHaveBeenCalledWith(
        "azzurra",
        expect.objectContaining({
          account: "AliceAccount",
          secure: true,
          secure_cipher: "TLSv1.3, TLS_AES_256_GCM_SHA384",
          certfp: "deadbeefcafef00d",
        }),
      );
    });

    it("#221 — drops bundle when secure_cipher is a non-string non-null value", async () => {
      const wc = await import("../lib/whoisCard");
      channelMock.fireEvent({ ...baseBundle, channels: null, secure_cipher: 42 });
      expect(wc.setWhoisBundle).not.toHaveBeenCalled();
    });
  });

  describe("archive_purged arm (UX-7-B 2026-05-22)", () => {
    it("purges scrollback + clears the resume cursor + reloads the archive list", async () => {
      const archive = await import("../lib/archive");
      const sb = await import("../lib/scrollback");
      const rb = await import("../lib/reconnectBackfill");
      const { channelKey } = await import("../lib/channelKey");

      channelMock.fireEvent({
        kind: "archive_purged",
        network_slug: "bahamut-test",
        target: "#bofh",
      });

      const key = channelKey("bahamut-test", "#bofh");
      expect(sb.purgeScrollback).toHaveBeenCalledWith(key);
      expect(rb.clearSeen).toHaveBeenCalledWith(key);
      expect(archive.loadArchive).toHaveBeenCalledWith("bahamut-test");
    });

    it("issue 2096 — also drops the server unread SEED for the purged key", async () => {
      // The seed is written by `/me` and by the join reply and by nothing
      // else, so without this the deleted window's count stands until the
      // next cold load. Harmless while no surface summed seed keys with no
      // window behind them; the archive launcher's rollup badge is that
      // surface, and a count nothing can clear is worse than no count.
      const selection = await import("../lib/selection");
      const { channelKey } = await import("../lib/channelKey");

      channelMock.fireEvent({
        kind: "archive_purged",
        network_slug: "bahamut-test",
        target: "#bofh",
      });

      expect(selection.clearServerSeedCount).toHaveBeenCalledWith(
        channelKey("bahamut-test", "#bofh"),
      );
    });

    it("issue 2096 — the refresh-only sibling does NOT drop the seed", async () => {
      // `archive_changed` (a PART) moves a window into the archive with its
      // rows and its unread INTACT — that unread is precisely what the badge
      // exists to surface. Only the DESTRUCTIVE delete clears.
      const selection = await import("../lib/selection");

      channelMock.fireEvent({ kind: "archive_changed", network_slug: "bahamut-test" });

      expect(selection.clearServerSeedCount).not.toHaveBeenCalled();
    });

    it("works for query-shaped targets too (peer-nick DM purge)", async () => {
      const sb = await import("../lib/scrollback");
      const { channelKey } = await import("../lib/channelKey");

      channelMock.fireEvent({
        kind: "archive_purged",
        network_slug: "azzurra",
        target: "alice",
      });

      expect(sb.purgeScrollback).toHaveBeenCalledWith(channelKey("azzurra", "alice"));
    });

    it("issue 2428 — works for the $server tab too (the /clear headline window)", async () => {
      // The server window's rows are keyed channelKey(slug, "$server")
      // (subscribe.ts), so the broadcast target "$server" purges the live
      // server pane exactly like a channel or DM target purges its own.
      const sb = await import("../lib/scrollback");
      const { channelKey } = await import("../lib/channelKey");

      channelMock.fireEvent({
        kind: "archive_purged",
        network_slug: "azzurra",
        target: "$server",
      });

      expect(sb.purgeScrollback).toHaveBeenCalledWith(channelKey("azzurra", "$server"));
    });

    it("drops archive_purged payload missing `target` (narrowing rejects)", async () => {
      const sb = await import("../lib/scrollback");

      channelMock.fireEvent({
        kind: "archive_purged",
        network_slug: "bahamut-test",
      });

      expect(sb.purgeScrollback).not.toHaveBeenCalled();
    });

    it("drops archive_purged payload missing `network_slug` (narrowing rejects)", async () => {
      const sb = await import("../lib/scrollback");

      channelMock.fireEvent({
        kind: "archive_purged",
        target: "#bofh",
      });

      expect(sb.purgeScrollback).not.toHaveBeenCalled();
    });

    it("archive_changed (refresh-only sibling) does NOT trigger purgeScrollback", async () => {
      const sb = await import("../lib/scrollback");
      const archive = await import("../lib/archive");

      channelMock.fireEvent({
        kind: "archive_changed",
        network_slug: "bahamut-test",
      });

      expect(sb.purgeScrollback).not.toHaveBeenCalled();
      expect(archive.loadArchive).toHaveBeenCalledWith("bahamut-test");
    });
  });

  // #84 — channel directory `/list` refresh progress pings. Server emits
  // three tiny payloads on the user-topic during a refresh run. Each arm
  // calls the matching channelDirectory store hook which re-GETs the
  // current directory view for that network.
  describe("directory progress pings (#84)", () => {
    it("dispatches directory_progress to onDirectoryProgress(network)", async () => {
      const cd = await import("../lib/channelDirectory");
      channelMock.fireEvent({ kind: "directory_progress", network: "libera", count: 42 });
      expect(cd.onDirectoryProgress).toHaveBeenCalledWith("libera");
    });

    it("dispatches directory_complete to onDirectoryComplete(network)", async () => {
      const cd = await import("../lib/channelDirectory");
      channelMock.fireEvent({ kind: "directory_complete", network: "libera", total: 100 });
      expect(cd.onDirectoryComplete).toHaveBeenCalledWith("libera");
    });

    it("dispatches directory_failed to onDirectoryFailed(network)", async () => {
      const cd = await import("../lib/channelDirectory");
      channelMock.fireEvent({ kind: "directory_failed", network: "libera", reason: "timeout" });
      expect(cd.onDirectoryFailed).toHaveBeenCalledWith("libera");
    });

    it("drops directory_progress with non-number count (narrowing rejects)", async () => {
      const cd = await import("../lib/channelDirectory");
      channelMock.fireEvent({ kind: "directory_progress", network: "libera", count: "x" });
      expect(cd.onDirectoryProgress).not.toHaveBeenCalled();
    });

    it("drops directory_complete missing network (narrowing rejects)", async () => {
      const cd = await import("../lib/channelDirectory");
      channelMock.fireEvent({ kind: "directory_complete", total: 1 });
      expect(cd.onDirectoryComplete).not.toHaveBeenCalled();
    });

    it("drops directory_failed with non-string reason (narrowing rejects)", async () => {
      const cd = await import("../lib/channelDirectory");
      channelMock.fireEvent({ kind: "directory_failed", network: "libera", reason: 99 });
      expect(cd.onDirectoryFailed).not.toHaveBeenCalled();
    });
  });

  // #630 — inbound-flood web-session sever. The server broadcasts
  // `web_session_severed` (code: "rate_limit_flood") on the user topic, THEN
  // revokes the bearer + closes the socket. The dispatcher (1) latches the
  // persistent flood flag so the re-login screen renders the dedicated banner
  // and (2) proactively drops local auth (clearLocalAuth → token null →
  // RequireAuth bounces to /login) so cic lands on the unauthenticated screen
  // deterministically, not via the WS reconnect-failure path. `code` is a
  // closed single-value set; a bad/absent code drops the payload.
  describe("web_session_severed arm (#630)", () => {
    it("latches setSeveredForFlood(true) on a valid rate_limit_flood event", async () => {
      const fs = await import("../lib/floodSever");
      channelMock.fireEvent({ kind: "web_session_severed", code: "rate_limit_flood" });
      expect(fs.setSeveredForFlood).toHaveBeenCalledWith(true);
    });

    it("drops local auth so cic lands on the unauthenticated screen", async () => {
      const authMod = await import("../lib/auth");
      channelMock.fireEvent({ kind: "web_session_severed", code: "rate_limit_flood" });
      expect(authMod.clearLocalAuth).toHaveBeenCalled();
    });

    // Order is load-bearing: the flag MUST be latched BEFORE auth is cleared,
    // so it is already set when the login screen reads it (and clearLocalAuth's
    // setToken(null) must never reset it — verified in floodSever.test.ts).
    it("latches the flood flag BEFORE clearing auth", async () => {
      const fs = await import("../lib/floodSever");
      const authMod = await import("../lib/auth");
      channelMock.fireEvent({ kind: "web_session_severed", code: "rate_limit_flood" });
      const flagOrder = vi.mocked(fs.setSeveredForFlood).mock.invocationCallOrder[0];
      const clearOrder = vi.mocked(authMod.clearLocalAuth).mock.invocationCallOrder[0];
      if (flagOrder === undefined || clearOrder === undefined) {
        throw new Error("both setSeveredForFlood and clearLocalAuth must have been called");
      }
      expect(flagOrder).toBeLessThan(clearOrder);
    });

    // #1338 X-S14 — the sever ACTION (drop to login) does not depend on the
    // code; the code only selects the copy. An additively-added sever reason
    // must therefore still bounce the user to the login screen, generic
    // banner and all, instead of leaving them on a dead shell holding a
    // revoked bearer waiting for the WS reconnect-failure path (#630's
    // stated must-not-happen).
    it("clears auth on an unrecognised code (unknown-is-never-fatal)", async () => {
      const authMod = await import("../lib/auth");
      channelMock.fireEvent({ kind: "web_session_severed", code: "operator_kill" });
      expect(authMod.clearLocalAuth).toHaveBeenCalled();
    });

    it("does NOT latch the flood copy for an unrecognised code", async () => {
      const fs = await import("../lib/floodSever");
      channelMock.fireEvent({ kind: "web_session_severed", code: "operator_kill" });
      expect(fs.setSeveredForFlood).not.toHaveBeenCalled();
    });

    // The tolerance is over the VALUE of a required field, not over its
    // absence: a payload with no `code` is malformed, not additive, and the
    // narrower still rejects it.
    it("drops the event when code is missing (narrower rejects)", async () => {
      const fs = await import("../lib/floodSever");
      const authMod = await import("../lib/auth");
      channelMock.fireEvent({ kind: "web_session_severed" });
      expect(fs.setSeveredForFlood).not.toHaveBeenCalled();
      expect(authMod.clearLocalAuth).not.toHaveBeenCalled();
    });

    it("does NOT latch the flag for unrelated events", async () => {
      const fs = await import("../lib/floodSever");
      channelMock.fireEvent({ kind: "channels_changed" });
      expect(fs.setSeveredForFlood).not.toHaveBeenCalled();
    });
  });
});

// Pure narrowUserEvent tests — no mock setup needed; narrowUserEvent is a
// stateless predicate exported for unit-testing (matches wireNarrow.ts
// siblings: narrowChannelEvent et al.).
describe("narrowUserEvent — directory pings", () => {
  it("narrows directory_progress", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "directory_progress", network: "libera", count: 42 })).toEqual({
      kind: "directory_progress",
      network: "libera",
      count: 42,
    });
  });

  it("narrows directory_complete", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "directory_complete", network: "libera", total: 100 })).toEqual({
      kind: "directory_complete",
      network: "libera",
      total: 100,
    });
  });

  it("narrows directory_failed", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({ kind: "directory_failed", network: "libera", reason: "timeout" }),
    ).toEqual({ kind: "directory_failed", network: "libera", reason: "timeout" });
  });

  it("rejects directory_progress with non-number count", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({ kind: "directory_progress", network: "libera", count: "x" }),
    ).toBeNull();
  });

  it("rejects directory_complete missing network", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "directory_complete", total: 1 })).toBeNull();
  });
});

// #140 — names_reply narrowing. Reuses the shared narrowMembers helper
// (same as the channel-topic members_seeded arm); a malformed member
// element drops the whole payload rather than rendering a half-typed row.
describe("narrowUserEvent — names_reply (#140)", () => {
  it("narrows a well-formed roster", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({
        kind: "names_reply",
        network: "azzurra",
        channel: "#bofh",
        members: [
          { nick: "alice", modes: ["@"] },
          { nick: "carol", modes: [] },
        ],
      }),
    ).toEqual({
      kind: "names_reply",
      network: "azzurra",
      channel: "#bofh",
      members: [
        { nick: "alice", modes: ["@"] },
        { nick: "carol", modes: [] },
      ],
    });
  });

  it("narrows an empty roster (366 with zero names)", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({ kind: "names_reply", network: "azzurra", channel: "#ghost", members: [] }),
    ).toEqual({ kind: "names_reply", network: "azzurra", channel: "#ghost", members: [] });
  });

  it("rejects a names_reply missing channel", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "names_reply", network: "azzurra", members: [] })).toBeNull();
  });

  it("rejects a names_reply whose members array has a malformed element", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({
        kind: "names_reply",
        network: "azzurra",
        channel: "#bofh",
        members: [
          { nick: "alice", modes: ["@"] },
          { nick: 42, modes: [] },
        ],
      }),
    ).toBeNull();
  });
});

// #238 — links_bundle: the /links topology reply. ANY malformed element drops
// the WHOLE bundle (strict — a partial topology is a server bug). An EMPTY
// entries array is VALID (the restricted/hidden-topology signal).
//
// #1393d — the arm that made the two axes worth separating out loud, because
// conflating them is what kept its last tolerance alive for a whole slice:
//
//   * `mask: null` — a VALUE the server really emits, and it MEANS something
//     (`null` ⇒ the bare full-mesh request, non-null ⇒ "no server matches
//     <mask>"). Accepted, and the typespec `String.t() | nil` is why.
//   * `mask` key ABSENT — not a value at all. `| nil` says nothing about
//     whether the KEY may be missing, and the generated schema marks it
//     required, so no grappa running this code omits it. Rejected.
describe("narrowUserEvent — links_bundle (#238)", () => {
  it("narrows a well-formed topology", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({
        kind: "links_bundle",
        network: "azzurra",
        mask: null,
        entries: [
          { server: "hub", linked_to: "hub", hopcount: 0, description: "the hub" },
          { server: "leaf", linked_to: "hub", hopcount: 1, description: null },
        ],
      }),
    ).toEqual({
      kind: "links_bundle",
      network: "azzurra",
      mask: null,
      entries: [
        { server: "hub", linked_to: "hub", hopcount: 0, description: "the hub" },
        { server: "leaf", linked_to: "hub", hopcount: 1, description: null },
      ],
    });
  });

  it("narrows an empty topology with a null mask (restricted / hidden — bare 365)", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({ kind: "links_bundle", network: "azzurra", mask: null, entries: [] }),
    ).toEqual({ kind: "links_bundle", network: "azzurra", mask: null, entries: [] });
  });

  it("#513a — carries a non-null mask on an empty bundle (matched-nothing signal)", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({ kind: "links_bundle", network: "azzurra", mask: "all", entries: [] }),
    ).toEqual({ kind: "links_bundle", network: "azzurra", mask: "all", entries: [] });
  });

  // The two axes in one test, side by side, because reading `| nil` as
  // "optional field" is the specific mistake this slice was built out of.
  // Same arm, same field, two inputs, opposite verdicts.
  it("#1393d — a null mask is a VALUE and passes; an ABSENT mask key rejects", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    const base = { kind: "links_bundle", network: "azzurra", entries: [] };

    expect(narrowUserEvent({ ...base, mask: null })).toEqual({ ...base, mask: null });
    expect(narrowUserEvent(base)).toBeNull();
  });

  it("#513a — drops the bundle when mask is present but non-string / non-null", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({ kind: "links_bundle", network: "azzurra", mask: 42, entries: [] }),
    ).toBeNull();
  });

  it("accepts null linked_to / hopcount / description on an entry", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({
        kind: "links_bundle",
        network: "azzurra",
        mask: null,
        entries: [{ server: "lonely", linked_to: null, hopcount: null, description: null }],
      }),
    ).toEqual({
      kind: "links_bundle",
      network: "azzurra",
      mask: null,
      entries: [{ server: "lonely", linked_to: null, hopcount: null, description: null }],
    });
  });

  it("rejects a links_bundle missing the network field", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "links_bundle", mask: null, entries: [] })).toBeNull();
  });

  it("drops the WHOLE bundle when one entry has a non-string server", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({
        kind: "links_bundle",
        network: "azzurra",
        mask: null,
        entries: [
          { server: "hub", linked_to: "hub", hopcount: 0, description: null },
          { server: 42, linked_to: "hub", hopcount: 1, description: null },
        ],
      }),
    ).toBeNull();
  });

  it("drops the WHOLE bundle when one entry has a non-number hopcount", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({
        kind: "links_bundle",
        network: "azzurra",
        mask: null,
        entries: [{ server: "hub", linked_to: "hub", hopcount: "zero", description: null }],
      }),
    ).toBeNull();
  });

  it("rejects a links_bundle whose entries field is not an array", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(
      narrowUserEvent({ kind: "links_bundle", network: "azzurra", mask: null, entries: "nope" }),
    ).toBeNull();
  });
});

// #630 — web_session_severed: the inbound-flood sever event. #1338 X-S14
// widened `code` from the closed literal to any string: the server may add a
// sever reason additively (#447), and the event's action is code-independent,
// so narrowing on the value would drop a terminal event. Same posture as the
// `recover_result.reason` arm two cases up.
describe("narrowUserEvent — web_session_severed (#630, #1338)", () => {
  it("narrows a valid rate_limit_flood event", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "web_session_severed", code: "rate_limit_flood" })).toEqual({
      kind: "web_session_severed",
      code: "rate_limit_flood",
    });
  });

  it("passes an unrecognised code through verbatim", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "web_session_severed", code: "operator_kill" })).toEqual({
      kind: "web_session_severed",
      code: "operator_kill",
    });
  });

  it("rejects a missing code", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "web_session_severed" })).toBeNull();
  });

  it("rejects a non-string code", async () => {
    const { narrowUserEvent } = await import("../lib/userTopic");
    expect(narrowUserEvent({ kind: "web_session_severed", code: 42 })).toBeNull();
  });
});

// #1393d — the three user-topic arms vjt's strict ruling reaches.
//
// Each one carried a guard whose written comment justified a fallback for an
// ABSENT key while the code applied that same fallback to a PRESENT key
// carrying an unusable value. Those are two different events and the old
// guards could not tell them apart, so every field below is exercised as
// BOTH: a suite that only covered absence would re-create exactly the
// conflation it exists to pin.
//
// `whois_bundle.extra_lines` is the odd one and stays nullable on purpose:
// `Grappa.Session.Wire.whois_bundle_payload/0` declares it
// `[whois_extra_line()] | nil` and `reverse_extra_lines(nil)` really does
// emit `nil`, so `null` is a value the server SENDS. What it never sends is
// no key at all.
describe("narrowUserEvent — #1393d strict arms", () => {
  const invited = (overrides: Record<string, unknown> = {}) => ({
    kind: "window_invited",
    network: "azzurra",
    channel: "#grappa",
    state: "invited",
    inviter: "alice",
    ...overrides,
  });

  const stateChanged = (networkOverrides: Record<string, unknown> = {}) => ({
    kind: "connection_state_changed",
    user_id: "u1",
    network_id: 1,
    network_slug: "azzurra",
    from: "parked",
    to: "connected",
    reason: null,
    at: "2026-08-21T00:00:00Z",
    network: {
      slug: "azzurra",
      nick: "vjt",
      connection_state: "connected",
      connection_state_reason: null,
      connection_state_changed_at: "2026-08-21T00:00:00Z",
      recoverable: true,
      ...networkOverrides,
    },
  });

  const whois = (overrides: Record<string, unknown> = {}) => ({
    kind: "whois_bundle",
    network: "azzurra",
    target: "alice",
    source: "user",
    user: null,
    host: null,
    realname: null,
    server: null,
    server_info: null,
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
    // Issue 2597 (protocol 62) — on every bundle a current server emits.
    grappa_client_ips: null,
    grappa_client_last_known_ip: null,
    ...overrides,
  });

  describe("window_invited.inviter (#902 — was: mint the `*` sentinel)", () => {
    it("carries a real inviter through", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(invited())).toMatchObject({ inviter: "alice" });
    });

    it("rejects an ABSENT inviter", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const { inviter: _drop, ...without } = invited();
      expect(narrowUserEvent(without)).toBeNull();
    });

    it("rejects a null inviter (present, unusable)", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(invited({ inviter: null }))).toBeNull();
    });

    it("rejects a non-string inviter (present, unusable)", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(invited({ inviter: 42 }))).toBeNull();
    });

    // The generated schema types `inviter` as a free `"s"`, so validating
    // against it alone would ACCEPT the empty string where the hand guard
    // rejected it — a strictness loss the census cannot see, because its
    // mutation matrix never produces `""`. No nick is empty on IRC: an empty
    // inviter is a present-and-unusable value, which is precisely the class
    // this slice rejects.
    it("rejects an EMPTY inviter, which the schema alone would let through", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(invited({ inviter: "" }))).toBeNull();
    });

    it("never mints the `*` sentinel from a payload that did not carry it", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      for (const bad of [null, 42, "", {}]) {
        expect(narrowUserEvent(invited({ inviter: bad }))).toBeNull();
      }
      const { inviter: _drop, ...without } = invited();
      expect(narrowUserEvent(without)).toBeNull();
    });
  });

  describe("connection_state_changed.network.recoverable (#581 — was: default false)", () => {
    it("carries a true recoverable through", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(stateChanged())).toMatchObject({
        network: { recoverable: true },
      });
    });

    it("carries a false recoverable through as data, not as a default", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(stateChanged({ recoverable: false }))).toMatchObject({
        network: { recoverable: false },
      });
    });

    it("rejects an ABSENT recoverable", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const payload = stateChanged();
      delete (payload.network as Record<string, unknown>).recoverable;
      expect(narrowUserEvent(payload)).toBeNull();
    });

    it("rejects a null recoverable (present, unusable)", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(stateChanged({ recoverable: null }))).toBeNull();
    });

    it("rejects a non-boolean recoverable (present, unusable)", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(stateChanged({ recoverable: "true" }))).toBeNull();
    });

    // The old guard answered every one of those with `false` — the value
    // that hides the /recover button. Silently withdrawing an affordance is
    // worse than dropping the update, because the update recurs and the
    // missing button does not announce itself.
    it("never defaults a malformed recoverable to false", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      for (const bad of [null, "true", 0, {}]) {
        expect(narrowUserEvent(stateChanged({ recoverable: bad }))).toBeNull();
      }
    });
  });

  describe("whois_bundle.extra_lines (#221 — the tolerance with no written reason)", () => {
    it("accepts an explicit null, which the server really does emit", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(whois())).toMatchObject({ extra_lines: null });
    });

    it("carries a populated list through", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const lines = [{ numeric: 320, text: "is a bot" }];
      expect(narrowUserEvent(whois({ extra_lines: lines }))).toMatchObject({
        extra_lines: lines,
      });
    });

    // The one case the `!== undefined` guard swallowed, and the only one
    // that separates this arm from a plain nullable field.
    it("rejects an ABSENT extra_lines key", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const { extra_lines: _drop, ...without } = whois();
      expect(narrowUserEvent(without)).toBeNull();
    });

    it("still rejects a malformed element (unchanged)", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(whois({ extra_lines: [{ numeric: "320" }] }))).toBeNull();
    });

    it("still rejects a non-array extra_lines (unchanged)", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(whois({ extra_lines: "nope" }))).toBeNull();
    });
  });

  // Issue 2597 (protocol 62) — where the grappa user holding the target
  // connects from, for an IRC operator or a grappa admin. Additive and
  // absence-tolerant (a pre-62 server omits both keys, and null is what it
  // means); anything PRESENT is held to the type.
  describe("whois_bundle grappa_client_* (issue 2597)", () => {
    it("carries the live addresses through", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(
        narrowUserEvent(whois({ grappa_client_ips: ["2001:db8::7", "203.0.113.9"] })),
      ).toMatchObject({
        grappa_client_ips: ["2001:db8::7", "203.0.113.9"],
        grappa_client_last_known_ip: null,
      });
    });

    it("carries [] beside the last known address through", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(
        narrowUserEvent(
          whois({ grappa_client_ips: [], grappa_client_last_known_ip: "198.51.100.7" }),
        ),
      ).toMatchObject({ grappa_client_ips: [], grappa_client_last_known_ip: "198.51.100.7" });
    });

    it("reads both keys ABSENT (a pre-62 server) as null", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const { grappa_client_ips: _ips, grappa_client_last_known_ip: _last, ...without } = whois();
      expect(narrowUserEvent(without)).toMatchObject({
        grappa_client_ips: null,
        grappa_client_last_known_ip: null,
      });
    });

    it("rejects a non-string address", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(whois({ grappa_client_ips: ["203.0.113.9", 42] }))).toBeNull();
    });

    it("rejects a non-array grappa_client_ips", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(whois({ grappa_client_ips: "203.0.113.9" }))).toBeNull();
    });

    it("rejects a non-string last known address", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(whois({ grappa_client_last_known_ip: 42 }))).toBeNull();
    });
  });

  // issue 2219 — the detach arm. A network leaving the session is not a
  // state transition, so it arrives as its own kind and the client's whole
  // job is to re-read the two surfaces that own the answer.
  describe("network_detached", () => {
    const detached = (over: Record<string, unknown> = {}) => ({
      kind: "network_detached",
      network_id: 1,
      network_slug: "libera",
      ...over,
    });

    it("re-reads BOTH /me and /networks", async () => {
      const nw = await import("../lib/networks");
      channelMock.fireEvent(detached());
      // Two endpoints, two rows: the sidebar hangs off `GET /networks` and
      // the `$home` list off the `/me` envelope. Refetching only the former
      // would leave `$home` offering a [Reconnect] chip for a network whose
      // every route now answers the iso 404.
      expect(nw.refetchNetworks).toHaveBeenCalled();
      expect(nw.refetchUser).toHaveBeenCalled();
    });

    it("originates no state of its own", async () => {
      const home = await import("../lib/home");
      channelMock.fireEvent(detached());
      // cic never originates state. The row goes when the two reads say it
      // is gone — patching a store on the way past would be this client
      // deciding, and it is the tab that did NOT initiate the detach that
      // has to be right here.
      expect(home.patchHomeNetwork).not.toHaveBeenCalled();
    });

    it("drops a payload naming no network", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const { network_slug: _drop, ...without } = detached();
      expect(narrowUserEvent(without)).toBeNull();
      expect(narrowUserEvent(detached({ network_id: "1" }))).toBeNull();
    });

    it("accepts the well-formed payload verbatim", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(detached())).toMatchObject({
        kind: "network_detached",
        network_id: 1,
        network_slug: "libera",
      });
    });
  });

  // issue 2219 F2 — the twin. The detach announcing itself while the
  // attach stayed silent left a second tab offering a network the account
  // already holds, so both directions take the same two reads.
  describe("network_attached", () => {
    const attached = (over: Record<string, unknown> = {}) => ({
      kind: "network_attached",
      network_id: 1,
      network_slug: "libera",
      ...over,
    });

    it("re-reads BOTH /me and /networks", async () => {
      const nw = await import("../lib/networks");
      channelMock.fireEvent(attached());
      expect(nw.refetchUser).toHaveBeenCalled();
      expect(nw.refetchNetworks).toHaveBeenCalled();
    });

    it("drops a payload naming no network", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const { network_slug: _drop, ...without } = attached();
      expect(narrowUserEvent(without)).toBeNull();
      expect(narrowUserEvent(attached({ network_id: "1" }))).toBeNull();
    });

    it("accepts the well-formed payload verbatim", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(attached())).toMatchObject({
        kind: "network_attached",
        network_id: 1,
        network_slug: "libera",
      });
    });
  });

  // issue 2656 — keepnick's own event, sent on every toggle. Nothing in cic
  // renders the switch before S3, so the arm acts on nothing; but it must
  // READ the frame, or each toggle latches the sticky wire-drop banner on
  // every cic the subject has open (review of PR 2688, F1).
  describe("keep_nick_changed", () => {
    const changed = (over: Record<string, unknown> = {}) => ({
      kind: "keep_nick_changed",
      network_id: 1,
      network_slug: "libera",
      keep_nick: true,
      ...over,
    });

    it("is read, not dropped: the frame never reaches the wire-drop latch", async () => {
      const wireDrop = await import("../lib/wireDrop");
      channelMock.fireEvent(changed());
      channelMock.fireEvent(changed({ keep_nick: false }));
      expect(wireDrop.droppedKind()).toBeNull();

      // Positive control on the same latch: a frame this cic cannot read
      // does reach it.
      const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
      channelMock.fireEvent(changed({ keep_nick: "yes" }));
      warn.mockRestore();
      expect(wireDrop.droppedKind()).toBe("keep_nick_changed");
    });

    it("drops a payload naming no network or carrying no boolean", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      const { network_slug: _drop, ...without } = changed();
      expect(narrowUserEvent(without)).toBeNull();
      expect(narrowUserEvent(changed({ keep_nick: "true" }))).toBeNull();
    });

    it("accepts the well-formed payload verbatim", async () => {
      const { narrowUserEvent } = await import("../lib/userTopic");
      expect(narrowUserEvent(changed())).toMatchObject({
        kind: "keep_nick_changed",
        network_id: 1,
        network_slug: "libera",
        keep_nick: true,
      });
    });
  });
});
