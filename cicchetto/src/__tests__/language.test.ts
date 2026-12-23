import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { BannerEntry } from "../lib/errorBanners";

// Issue 362 — the choice of the language, across the starts of the page.
//
// A page never changes its language: another language is another start. So the
// unit here is not one module but a browser that starts pages: `follow` starts
// a new one each time the page asks for a load, with the real i18n, auth and
// displayPrefs on one storage, and counts them. The server is a stub.

const KEY = "cicchetto.language";

type Server = {
  language: string | undefined;
  persisted: boolean;
  timeFormat: string;
  getAnswers: boolean;
  putAnswers: boolean;
  puts: Record<string, unknown>[];
};
let server: Server;
let loads: number;
let loaded: string | undefined;

const json = (body: unknown) => Promise.resolve(new Response(JSON.stringify(body)));

const language = () => (server.language === undefined ? {} : { language: server.language });

function answer(url: string, init: RequestInit | undefined): Promise<Response> {
  if (url === "/auth/login") {
    return json({
      token: "bearer",
      subject: { kind: "user", id: "u1", name: "alice" },
      ...language(),
    });
  }
  if (url === "/auth/logout") return json({});
  // The networks and the rest of the shell are not in these cases.
  if (url !== "/me/settings/display-prefs") return new Promise(() => {});
  if (init?.method === "PUT") {
    const { display_prefs } = JSON.parse(String(init.body)) as {
      display_prefs: Record<string, unknown>;
    };
    server.puts.push(display_prefs);
    if (!server.putAnswers) return Promise.reject(new TypeError("offline"));
    // As the server does: a map without the field keeps the stored language.
    if (server.language !== undefined && typeof display_prefs.language === "string") {
      server.language = display_prefs.language;
    }
  } else if (!server.getAnswers) return Promise.reject(new TypeError("offline"));
  return json({
    persisted: server.persisted,
    display_prefs: {
      time_format: server.timeFormat,
      colored_nicklist: false,
      presence_filter: {},
      ...language(),
    },
  });
}

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

let dispose = (): void => {};

async function start() {
  dispose();
  vi.resetModules();
  const load = (url?: string) => {
    loads += 1;
    loaded = url;
  };
  vi.doMock("../lib/documentNavigation", () => ({
    loadDocument: load,
    replaceDocument: load,
    reloadDocument: load,
  }));
  const { createRoot } = await import("solid-js");
  const { t } = await import("../lib/i18n");
  const auth = await import("../lib/auth");
  const prefs = await import("../lib/displayPrefs");
  const { getTimeFormat } = await import("../lib/timeFormat");
  const { activeBanners } = await import("../lib/errorBanners");
  createRoot((d) => {
    dispose = d;
    prefs.mountDisplayPrefsSync();
  });
  await flush();
  return {
    auth,
    prefs,
    getTimeFormat,
    lang: () => document.documentElement.lang,
    connect: () => t("login.connect"),
    notice: (): BannerEntry | undefined =>
      activeBanners().find((b) => b.source === "language-changed"),
  };
}
type Page = Awaited<ReturnType<typeof start>>;

/** Starts a page for each load that was asked for, and gives the last one. */
async function follow(page: Page): Promise<Page> {
  let last = page;
  for (let started = 0; started < loads; started += 1) {
    if (started === 5) throw new Error("the page loads for ever");
    last = await start();
  }
  return last;
}

async function login(page: Page): Promise<{ page: Page; settled: boolean }> {
  let settled = false;
  void page.auth.login("alice", "secret").then(() => {
    settled = true;
  });
  await flush();
  await flush();
  const wasSettled = settled;
  return { page: await follow(page), settled: wasSettled };
}

const signedIn = () => {
  localStorage.setItem("grappa-token", "bearer");
  localStorage.setItem("grappa-subject", JSON.stringify({ kind: "user", id: "u1", name: "alice" }));
};

/** A browser that drops, or refuses, every write of the language. */
const languageWrites = (fate: "dropped" | "refused") => {
  const { setItem } = localStorage;
  vi.spyOn(localStorage, "setItem").mockImplementation((key, value) => {
    if (key !== KEY) setItem(key, value);
    else if (fate === "refused") throw new DOMException("full", "QuotaExceededError");
  });
};

beforeEach(() => {
  localStorage.clear();
  loads = 0;
  loaded = undefined;
  server = {
    language: "auto",
    persisted: true,
    timeFormat: "hms",
    getAnswers: true,
    putAnswers: true,
    puts: [],
  };
  vi.spyOn(navigator, "languages", "get").mockReturnValue(["en-GB"]);
  vi.spyOn(globalThis, "fetch").mockImplementation((url, init) => answer(String(url), init));
  vi.spyOn(console, "warn").mockImplementation(() => {});
});

afterEach(() => {
  dispose();
  dispose = () => {};
  vi.doUnmock("../lib/documentNavigation");
  vi.doUnmock("../locales/it.po");
  vi.restoreAllMocks();
  localStorage.clear();
  document.documentElement.lang = "";
});

describe("the login", () => {
  it("loads the page once more when the person has another language", async () => {
    server.language = "it";
    const first = await start();
    const { page, settled } = await login(first);
    expect(loads).toBe(1);
    // The caller must not go to "/" by itself on a page that is about to leave.
    expect(settled).toBe(false);
    expect(first.auth.token()).toBeNull();
    expect(page.auth.token()).toBe("bearer");
    expect(page.lang()).toBe("it");
    expect(page.connect()).toBe("Connetti");
    expect(page.notice()).toBeUndefined();
  });

  it.each([
    ["the same language", "en"],
    ["no choice", "auto"],
    ["a language that this client does not have", "xx"],
    ["a server that does not send it", undefined],
  ])("does not load the page again with %s", async (_, value) => {
    server.language = value;
    const { page, settled } = await login(await start());
    expect(loads).toBe(0);
    expect(settled).toBe(true);
    expect(page.auth.token()).toBe("bearer");
    expect(page.lang()).toBe("en");
    expect(page.notice()).toBeUndefined();
  });

  it("does not touch the copy when the server does not send the field", async () => {
    server.language = undefined;
    const page = await start();
    localStorage.setItem(KEY, "it");
    await login(page);
    expect(localStorage.getItem(KEY)).toBe("it");
  });

  it.each(["dropped", "refused"] as const)(
    "signs in without a load when the write of the language is %s",
    async (fate) => {
      server.language = "it";
      languageWrites(fate);
      const { page, settled } = await login(await start());
      expect(loads).toBe(0);
      expect(settled).toBe(true);
      expect(page.auth.token()).toBe("bearer");
      expect(page.notice()).toBeUndefined();
    },
  );

  it("loads once, and says nothing, when the texts of the language do not load", async () => {
    server.language = "it";
    vi.doMock("../locales/it.po", () => {
      throw new Error("no network");
    });
    const { page } = await login(await start());
    expect(loads).toBe(1);
    expect(page.lang()).toBe("en");
    expect(page.notice()).toBeUndefined();
  });

  it("holds for a shared session too", async () => {
    server.language = "it";
    const page = await start();
    void page.auth.installSession({
      token: "bearer",
      subject: { kind: "visitor", id: "v1" },
      language: "it",
    });
    await flush();
    expect(loads).toBe(1);
    expect(page.auth.token()).toBeNull();
    expect(localStorage.getItem("grappa-token")).toBe("bearer");
  });

  it("takes the query along, where a link that waits for the login is", async () => {
    server.language = "it";
    const page = await start();
    window.history.replaceState({}, "", "/login?go=azzurra%2F%23grappa");
    try {
      await login(page);
      expect(loaded).toBe("/?go=azzurra%2F%23grappa");
    } finally {
      window.history.replaceState({}, "", "/");
    }
  });

  it.each(["it", "auto"])(
    "leaves nothing of the person before when a shared session replaces theirs (%s)",
    async (theirs) => {
      signedIn();
      const page = await start();
      const { setDraft } = await import("../lib/compose");
      const { channelKey } = await import("../lib/channelKey");
      setDraft(channelKey("azzurra", "#grappa"), "a private line");
      expect(sessionStorage.getItem("cicchetto.composeDrafts")).toContain("a private line");

      server.language = theirs;
      void page.auth.installSession({
        token: "other",
        subject: { kind: "user", id: "u2", name: "bob" },
        language: theirs,
      });
      await flush();
      expect(loads).toBe(theirs === "it" ? 1 : 0);
      expect(sessionStorage.getItem("cicchetto.composeDrafts")).toBeNull();
      expect(localStorage.getItem("grappa-token")).toBe("other");
      expect(localStorage.getItem("grappa-subject")).toContain("bob");
      expect(localStorage.getItem(KEY)).toBe(theirs);
    },
  );
});

describe("a language changed on another device", () => {
  it("is a notice, and its button loads the page in that language", async () => {
    signedIn();
    server.language = "it";
    const page = await start();
    expect(loads).toBe(0);
    expect(page.lang()).toBe("en");
    expect(page.notice()?.message).toBe("The language was changed on another device.");
    page.notice()?.actionHint?.onAction();
    const next = await follow(page);
    expect(loads).toBe(1);
    expect(next.lang()).toBe("it");
    expect(next.notice()).toBeUndefined();
  });

  it("does not come back at every start when the texts do not load", async () => {
    signedIn();
    localStorage.setItem(KEY, "it");
    server.language = "it";
    vi.doMock("../locales/it.po", () => {
      throw new Error("no network");
    });
    const page = await start();
    expect(page.lang()).toBe("en");
    expect(page.notice()).toBeUndefined();
  });

  it.each([
    ["the server does not answer", () => (server.getAnswers = false)],
    ["the server does not send the field", () => (server.language = undefined)],
  ])("is not announced when %s, and the copy stays", async (_, set) => {
    signedIn();
    localStorage.setItem(KEY, "it");
    set();
    const page = await start();
    expect(page.lang()).toBe("it");
    expect(page.notice()).toBeUndefined();
    expect(localStorage.getItem(KEY)).toBe("it");
  });
});

describe("the choice in the settings", () => {
  it("is sent and loads the page, once", async () => {
    signedIn();
    const page = await start();
    page.prefs.syncedSetLanguage("it");
    await flush();
    const next = await follow(page);
    expect(loads).toBe(1);
    expect(server.language).toBe("it");
    expect(next.lang()).toBe("it");
  });

  it("does not load the page when the language stays the same", async () => {
    signedIn();
    const page = await start();
    page.prefs.syncedSetLanguage("en");
    await flush();
    expect(loads).toBe(0);
    expect(server.language).toBe("en");
  });

  it("takes the notice away when it keeps the language of the page", async () => {
    signedIn();
    server.language = "it";
    const page = await start();
    expect(page.notice()).toBeDefined();
    page.prefs.syncedSetLanguage("en");
    expect(page.notice()).toBeUndefined();
  });

  it("is sent again at the next start when the server did not get it", async () => {
    signedIn();
    const page = await start();
    server.putAnswers = false;
    page.prefs.syncedSetLanguage("it");
    await flush();
    expect(server.language).toBe("auto");
    // Meanwhile another device changed the time format: that one is not lost.
    server.timeFormat = "hm";
    server.putAnswers = true;
    const next = await follow(page);
    expect(next.lang()).toBe("it");
    expect(next.notice()).toBeUndefined();
    expect(server.language).toBe("it");
    expect(next.getTimeFormat()).toBe("hm");
    expect(server.puts.at(-1)).toMatchObject({ time_format: "hm", language: "it" });
  });

  it("is not sent with another preference once the server has it", async () => {
    signedIn();
    const page = await start();
    page.prefs.syncedSetLanguage("en");
    await flush();
    page.prefs.syncedSetTimeFormat("hm");
    await flush();
    expect(server.puts).toHaveLength(2);
    expect(server.puts[1]).not.toHaveProperty("language");
  });

  it("does not let a lost change of another preference send an old language", async () => {
    signedIn();
    localStorage.setItem("cic.displayPrefs.unsynced", "1");
    server.language = "it";
    const page = await start();
    expect(server.puts).toHaveLength(1);
    expect(server.puts[0]).not.toHaveProperty("language");
    expect(server.language).toBe("it");
    expect(page.notice()).toBeDefined();
  });

  it("stays to be sent when a map of before the choice is confirmed after it", async () => {
    signedIn();
    const page = await start();
    page.prefs.syncedSetLanguage("en");
    server.putAnswers = false;
    page.prefs.syncedSetLanguage("auto");
    await flush();
    expect(server.language).toBe("en");
    expect(page.prefs.buildWireMap().language).toBe("auto");
  });
});

describe("the logout", () => {
  it("keeps the page, shows no notice, and leaves no language behind", async () => {
    signedIn();
    localStorage.setItem(KEY, "it");
    server.language = "it";
    const page = await start();
    await page.auth.logout();
    await flush();
    expect(loads).toBe(0);
    expect(page.lang()).toBe("it");
    expect(page.notice()).toBeUndefined();
    expect(localStorage.getItem(KEY)).toBe("auto");
  });

  it("takes away a notice that was there", async () => {
    signedIn();
    server.language = "it";
    const page = await start();
    expect(page.notice()).toBeDefined();
    await page.auth.logout();
    expect(page.notice()).toBeUndefined();
  });

  it("drops a choice that was not sent: the next person did not make it", async () => {
    signedIn();
    const page = await start();
    server.putAnswers = false;
    page.prefs.syncedSetLanguage("en");
    await flush();
    await page.auth.logout();
    expect(page.prefs.buildWireMap()).not.toHaveProperty("language");
  });

  it.each(["auto", undefined])(
    "gives the next person, whose language is %s, the page of the browser",
    async (next) => {
      signedIn();
      localStorage.setItem(KEY, "it");
      server.language = "it";
      const page = await start();
      await page.auth.logout();
      server.language = next;
      const after = await login(page);
      expect(loads).toBe(1);
      expect(after.page.lang()).toBe("en");
      expect(after.page.auth.token()).toBe("bearer");
      expect(after.page.notice()).toBeUndefined();
    },
  );
});
