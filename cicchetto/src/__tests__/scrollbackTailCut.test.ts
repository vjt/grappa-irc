import { beforeEach, describe, expect, it, vi } from "vitest";
import type { ScrollbackMessage } from "../lib/api";
import { channelKey } from "../lib/channelKey";

// issue 2803 — the cut takes the end FURTHEST from the reader. A reader up in
// the history loses the newest rows, never the ones around them, and gets them
// back from the server on the way down. Everything here is the store's half;
// the pane's half (where the reader is) is a function the test supplies.
//
// `messages.id` is global, so rows are spaced by 10: a hole between two held
// rows cannot be read off the ids, only off the server's own list. That list
// is `server` below, and `expectRun` compares against it.

const mockCursor = vi.fn<() => number | null>(() => null);
const mockSetCursor = vi.fn<(...args: unknown[]) => Promise<void>>(() => Promise.resolve());
vi.mock("../lib/readCursor", () => ({
  getReadCursor: () => mockCursor(),
  setReadCursor: (...args: unknown[]) => mockSetCursor(...args),
}));
vi.mock("../lib/api", async (original) => ({
  ...(await original<typeof import("../lib/api")>()),
  listMessages: vi.fn(),
  listMessagesAfter: vi.fn(),
  countMessagesAfter: vi.fn(),
}));

const SLUG = "testnet";
const NAME = "#cut";
const key = channelKey(SLUG, NAME);

const mkRow = (n: number): ScrollbackMessage => ({
  id: n * 10,
  network: SLUG,
  channel: NAME,
  server_time: n * 10,
  kind: "privmsg",
  sender: "peer",
  body: `line ${n}`,
  meta: {},
});

let server: ScrollbackMessage[];
let reader: number | null;

const setup = async (rows: number) => {
  server = Array.from({ length: rows }, (_, i) => mkRow(i + 1));
  const api = await import("../lib/api");
  vi.mocked(api.listMessagesAfter).mockImplementation(async (_t, _s, _n, after, limit) =>
    server.filter((m) => m.id > after).slice(0, limit),
  );
  vi.mocked(api.listMessages).mockImplementation(async (_t, _s, _n, before) =>
    server
      .filter((m) => before === undefined || m.id < before)
      .slice(-50)
      .reverse(),
  );
  const readerRow = await import("../lib/readerRow");
  readerRow.setReaderRow((k) => (k === key ? reader : null));
  const store = await import("../lib/scrollback");
  for (const m of server) store.appendToScrollback(key, m);
  const arrive = (count: number): void => {
    for (let i = 0; i < count; i++) {
      const m = mkRow(server.length + 1);
      server.push(m);
      store.appendToScrollback(key, m);
    }
  };
  const held = (): number[] => (store.scrollbackByChannel()[key] ?? []).map((m) => m.id);
  const expectRun = (): void => {
    const ids = held();
    const from = server.findIndex((m) => m.id === ids[0]);
    expect(ids).toEqual(server.slice(from, from + ids.length).map((m) => m.id));
  };
  const badge = async (): Promise<number> => {
    const { unreadMessagesAfter } = await import("../lib/unreadCount");
    const far = store.farBehindByChannel()[key];
    if (far) return far.missed;
    return unreadMessagesAfter(
      store.scrollbackByChannel()[key] ?? [],
      mockCursor() ?? 0,
      null,
      store.measuredUnreadByChannel()[key],
      { ownNick: null, casemapping: "ascii", isSelfWindow: false },
    );
  };
  return { api, store, arrive, held, expectRun, badge };
};

beforeEach(() => {
  vi.resetModules();
  vi.clearAllMocks();
  localStorage.clear();
  localStorage.setItem("grappa-token", "tok");
  mockCursor.mockReturnValue(null);
  reader = null;
});

describe("issue 2803 — which end the cut takes", () => {
  it("a reader at the tail loses the oldest rows, as before", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, held, expectRun } = await setup(50);
    arrive(260);
    expect(held().length).toBe(store.UNREAD_RETENTION_CAP);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expect(store.tailUnheld(key)).toBe(false);
    expect(store.farBehindByChannel()[key]?.missed).toBe(260);
    expectRun();
  });

  it("a reader up keeps every row they have, and the newest go", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, held, expectRun, badge } = await setup(50);
    reader = 100;
    arrive(260);
    expect(held()[0]).toBe(10);
    expect(held()).toContain(500);
    expect(held().length).toBe(50 + store.UNREAD_RETENTION_CAP);
    expect(store.tailUnheld(key)).toBe(true);
    // The cursor is still in the pane: no banner, and the badge counts them all.
    expect(store.farBehindByChannel()[key]).toBeUndefined();
    expect(await badge()).toBe(260);
    expectRun();
  });

  it("a reader up but near the tail loses the oldest: that end is the further one", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, held, expectRun } = await setup(50);
    arrive(200);
    reader = server.at(-5)?.id ?? null;
    arrive(1);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expect(store.tailUnheld(key)).toBe(false);
    expect(held().length).toBe(store.UNREAD_RETENTION_CAP);
    expectRun();
  });

  it("read rows above the reader stay when only the unread ones are too many", async () => {
    mockCursor.mockReturnValue(6000);
    const { store, arrive, held, expectRun } = await setup(600);
    arrive(200);
    reader = 6000;
    arrive(1);
    expect(held()[0]).toBe(10);
    expect(held().length).toBe(600 + store.UNREAD_RETENTION_CAP);
    expect(store.tailUnheld(key)).toBe(true);
    expectRun();
  });

  it("never takes the reader's own row, wherever they are", async () => {
    mockCursor.mockReturnValue(0);
    const { arrive, held, expectRun } = await setup(200);
    for (const at of [1, 50, 100, 150, 199]) {
      reader = at * 10;
      if (!held().includes(reader)) continue;
      arrive(120);
      expect(held()).toContain(reader);
      expectRun();
    }
  });

  it("holds the ring cap for a reader up, whose cursor can then leave with the tail", async () => {
    const { store, arrive, held, expectRun, badge } = await setup(900);
    mockCursor.mockReturnValue(9000);
    reader = 50;
    arrive(150);
    mockCursor.mockReturnValue(10_500);
    arrive(3);
    expect(held().length).toBe(store.SCROLLBACK_RING_CAP);
    expect(held()[0]).toBe(10);
    // The unread rows are not in the pane: that is what far-behind says, and
    // its freeze is what keeps the cursor off rows nobody has seen.
    expect(store.farBehindByChannel()[key]).toMatchObject({ missed: 3, resumeFrom: 10_500 });
    expect(await badge()).toBe(3);
    expectRun();
  });

  it("does not ask where the reader is while nothing has to go", async () => {
    const { arrive } = await setup(20);
    const readerRow = await import("../lib/readerRow");
    const ask = vi.fn(() => 10);
    readerRow.setReaderRow(ask);
    arrive(20);
    expect(ask).not.toHaveBeenCalled();
  });

  it("an older page stays: rows arriving later do not cut it off again", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, held, api } = await setup(300);
    reader = held()[2] ?? null;
    arrive(10);
    const head = held()[0];
    await store.loadMore(SLUG, NAME);
    const older = held()[0];
    expect(older).toBeLessThan(head ?? 0);
    reader = held()[2] ?? null;
    arrive(100);
    expect(held()[0]).toBe(older);
    expect(held().length).toBeLessThanOrEqual(2 * store.UNREAD_RETENTION_CAP);
    expect(vi.mocked(api.listMessages)).toHaveBeenCalledTimes(1);
  });
});

describe("issue 2803 — the way back down", () => {
  const cutWindow = async () => {
    mockCursor.mockReturnValue(500);
    const t = await setup(50);
    reader = 100;
    t.arrive(460);
    expect(t.store.tailUnheld(key)).toBe(true);
    return t;
  };

  it("loadNewer brings the cut rows back in order, page by page, up to the tail", async () => {
    const { store, arrive, held, expectRun, badge } = await cutWindow();
    await store.loadNewer(SLUG, NAME);
    expect(store.tailUnheld(key)).toBe(true);
    expect(await badge()).toBe(460);
    await store.loadNewer(SLUG, NAME);
    expect(store.tailUnheld(key)).toBe(false);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expect(await badge()).toBe(460);
    expectRun();
    reader = null;
    arrive(1);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expectRun();
  });

  it("a row that arrives while the last page is on the wire is not lost", async () => {
    const { store, api, held, arrive, expectRun } = await cutWindow();
    await store.loadNewer(SLUG, NAME);
    // Whoever pages down is at the loaded bottom.
    reader = held().at(-3) ?? null;
    vi.mocked(api.listMessagesAfter).mockImplementationOnce(async (_t, _s, _n, after, limit) => {
      const page = server.filter((m) => m.id > after).slice(0, limit);
      arrive(1);
      return page;
    });
    await store.loadNewer(SLUG, NAME);
    expect(store.tailUnheld(key)).toBe(false);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expectRun();
  });

  it("a page asked before a cut is dropped, not laid past the hole", async () => {
    mockCursor.mockReturnValue(500);
    const { store, api, arrive, expectRun } = await setup(50);
    arrive(190);
    reader = 100;
    let answer: (rows: ScrollbackMessage[]) => void = () => {};
    vi.mocked(api.listMessagesAfter).mockImplementationOnce(
      () => new Promise((resolve) => (answer = resolve)),
    );
    // The row this page abuts is cut while the page is on the wire.
    arrive(10);
    const pending = store.loadNewer(SLUG, NAME);
    mockCursor.mockReturnValue(100);
    arrive(1);
    answer(server.slice(-1));
    await pending;
    expectRun();
  });

  it("the cursor can go through the held rows and the count follows it down", async () => {
    const { badge } = await cutWindow();
    mockCursor.mockReturnValue(1500);
    expect(await badge()).toBe(360);
  });

  it("returnToTail lands on the newest rows and takes live rows again", async () => {
    const { store, arrive, held, expectRun } = await cutWindow();
    await store.returnToTail(SLUG, NAME);
    expect(store.tailUnheld(key)).toBe(false);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    reader = null;
    arrive(1);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expectRun();
  });

  it("returnToTail keeps a row that arrived while its page was on the wire", async () => {
    const { store, api, arrive, held, expectRun } = await cutWindow();
    vi.mocked(api.listMessages).mockImplementationOnce(async () => {
      const page = server.slice(-50).reverse();
      arrive(1);
      return page;
    });
    await store.returnToTail(SLUG, NAME);
    await vi.waitFor(() => expect(store.tailUnheld(key)).toBe(false));
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expectRun();
  });

  it("dismissing marks read up to the newest row known, not the newest held", async () => {
    const { store, arrive } = await setup(900);
    mockCursor.mockReturnValue(9000);
    reader = 50;
    arrive(150);
    mockCursor.mockReturnValue(10_500);
    arrive(3);
    expect(store.dismissFarBehind(SLUG, NAME)).toBe(server.at(-1)?.id);
  });

  it("a window left with its tail cut is loaded afresh when it is opened again", async () => {
    mockCursor.mockReturnValue(500);
    const { store, api, arrive, held, expectRun } = await setup(50);
    vi.mocked(api.countMessagesAfter).mockResolvedValue({ gap: 0, messages: 0, events: 0 });
    await store.loadInitialScrollback(SLUG, NAME);
    expect(store.wasLoaded(SLUG, NAME)).toBe(true);
    reader = 100;
    arrive(460);
    reader = null;
    vi.mocked(api.countMessagesAfter).mockResolvedValue({ gap: 460, messages: 460, events: 0 });
    expect(store.wasLoaded(SLUG, NAME)).toBe(false);
    await store.loadInitialScrollback(SLUG, NAME);
    expect(store.wasLoaded(SLUG, NAME)).toBe(true);
    expect(store.tailUnheld(key)).toBe(false);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expect(store.farBehindByChannel()[key]?.missed).toBe(460);
    expectRun();
  });

  it("a jump to the unread rows leaves the tail, so a live row opens no hole", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, held, expectRun } = await setup(50);
    arrive(460);
    expect(await store.jumpToUnread(SLUG, NAME)).toBe(true);
    expect(store.tailUnheld(key)).toBe(true);
    arrive(1);
    expect(held().at(-1)).not.toBe(server.at(-1)?.id);
    expectRun();
  });

  it("a jump to a message leaves the tail too, and paging down closes on the live rows", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, held, expectRun } = await setup(50);
    arrive(460);
    expect(await store.jumpToMessage(SLUG, NAME, 600)).toBe(true);
    expect(store.tailUnheld(key)).toBe(true);
    arrive(1);
    expectRun();
    while (store.tailUnheld(key)) await store.loadNewer(SLUG, NAME);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expectRun();
  });

  it("a full page after a gap nobody saw does not prove the tail: a live row opens no hole", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, held, expectRun } = await setup(50);
    arrive(260);
    // The socket was away: the server has rows this pane was never told of.
    for (let i = 0; i < 300; i++) server.push(mkRow(server.length + 1));
    mockCursor.mockReturnValue(2500);
    // Its full page ends past the last held row, and short of the tail.
    expect(await store.jumpToMessage(SLUG, NAME, 1000)).toBe(true);
    expect(await store.jumpToMessage(SLUG, NAME, 500)).toBe(true);
    await store.loadNewer(SLUG, NAME);
    expect(held().at(-1)).toBeGreaterThan(3100);
    expect(store.tailUnheld(key)).toBe(true);
    arrive(1);
    expectRun();
    while (store.tailUnheld(key)) await store.loadNewer(SLUG, NAME);
    expect(held().at(-1)).toBe(server.at(-1)?.id);
    expectRun();
  });

  // A pane left on its last 50 rows, with the target far above them.
  const jumpAbove = async (target: number, cursor: number) => {
    const t = await setup(900);
    mockCursor.mockReturnValue(cursor);
    await t.store.returnToTail(SLUG, NAME);
    const before = await t.badge();
    expect(await t.store.jumpToMessage(SLUG, NAME, target)).toBe(true);
    return { ...t, before };
  };

  it("a jump far above the read position keeps the whole unread count", async () => {
    const { store, arrive, badge, before } = await jumpAbove(1000, 8950);
    expect(before).toBe(5);
    expect(await badge()).toBe(5);
    expect(store.farBehindByChannel()[key]).toMatchObject({ missed: 5, resumeFrom: 8950 });
    arrive(1);
    expect(await badge()).toBe(6);
  });

  it("a jump whose region ends among the unread rows keeps the whole count too", async () => {
    // after(6700) ends at 8700: 10 of the 40 unread rows are in the region.
    const { store, arrive, badge, before } = await jumpAbove(6700, 8600);
    expect(before).toBe(40);
    expect(store.farBehindByChannel()[key]).toBeUndefined();
    expect(await badge()).toBe(40);
    arrive(1);
    expect(await badge()).toBe(41);
  });

  it("a cursor that comes back into the held rows turns the banner into the divider's count", async () => {
    const { store, arrive, badge } = await setup(900);
    mockCursor.mockReturnValue(9000);
    reader = 50;
    arrive(150);
    mockCursor.mockReturnValue(10_500);
    arrive(3);
    expect(store.farBehindByChannel()[key]).toBeDefined();
    await store.loadNewer(SLUG, NAME);
    expect(store.farBehindByChannel()[key]).toBeUndefined();
    expect(await badge()).toBe(3);
  });

  it("a purge forgets that the tail was cut", async () => {
    const { store } = await cutWindow();
    store.purgeScrollback(key);
    expect(store.tailUnheld(key)).toBe(false);
  });
});

describe("issue 2803 — a row moved here from another window", () => {
  // The answer to a /ctcp or a /ping: filed on the server under the peer's
  // window, so no page of THIS one ever carries it.
  const moved = (): ScrollbackMessage => ({
    ...mkRow(server.length + 1),
    id: server.length * 10 + 5,
    kind: "notice",
    body: "answer",
  });

  it("is added at once while the tail is held", async () => {
    const { store, held } = await setup(20);
    const row = moved();
    store.appendMovedRow(key, row);
    expect(held().at(-1)).toBe(row.id);
  });

  it("brings the tail back first when it is not, and is shown there", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, held } = await setup(50);
    reader = 100;
    arrive(460);
    expect(store.tailUnheld(key)).toBe(true);
    reader = null;
    const row = moved();
    await store.appendMovedRow(key, row);
    expect(store.tailUnheld(key)).toBe(false);
    expect(held().at(-1)).toBe(row.id);
    expect(held().at(-2)).toBe(server.at(-1)?.id);
  });

  // Nobody asked for the bottom: the unread rows that the swap takes out of the
  // pane are said to be unread, and the banner holds the cursor.
  it("leaves the unread rows unread", async () => {
    mockCursor.mockReturnValue(500);
    const { store, arrive, badge } = await setup(50);
    reader = 100;
    arrive(260);
    await store.appendMovedRow(key, moved());
    expect(store.farBehindByChannel()[key]?.resumeFrom).toBe(500);
    expect(await badge()).toBeGreaterThanOrEqual(260);
    expect(store.measuredUnreadByChannel()[key]).toBeUndefined();
  });

  it("is dropped if the account changed while the tail was fetched", async () => {
    mockCursor.mockReturnValue(500);
    const { api, store, arrive, held } = await setup(50);
    reader = 100;
    arrive(260);
    let land: (rows: ScrollbackMessage[]) => void = () => {};
    vi.mocked(api.listMessages).mockReturnValueOnce(
      new Promise((resolve) => {
        land = resolve;
      }),
    );
    const done = store.appendMovedRow(key, moved());
    const { setToken } = await import("../lib/auth");
    setToken("someone-else");
    land([]);
    await done;
    expect(held()).toEqual([]);
  });
});

describe("issue 2803 — who says where the reader is", () => {
  it("a pane that goes away takes back its own answer, never its successor's", async () => {
    const { readerRow, setReaderRow } = await import("../lib/readerRow");
    const leaveOld = setReaderRow(() => 1);
    const leaveNew = setReaderRow(() => 2);
    leaveOld();
    expect(readerRow(key)).toBe(2);
    leaveNew();
    expect(readerRow(key)).toBeNull();
  });
});
