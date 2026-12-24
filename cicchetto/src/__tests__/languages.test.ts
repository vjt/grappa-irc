import { afterEach, describe, expect, it, vi } from "vitest";
import { browserLanguage, LANGUAGE_READ_MS, leaveLanguage, leftLanguage } from "../lib/languages";

// Issue 362 — how the service worker knows the language of the page. jsdom has
// no Cache API: these are the three calls that the module makes.
function browserWithCaches() {
  const stores = new Map<string, Map<string, Response>>();
  const storage = {
    open: async (name: string) => {
      const store = stores.get(name) ?? new Map<string, Response>();
      stores.set(name, store);
      return { put: async (url: string, entry: Response) => void store.set(url, entry) };
    },
    match: async (url: string, { cacheName }: { cacheName: string }) =>
      stores.get(cacheName)?.get(url)?.clone(),
  };
  vi.stubGlobal("caches", storage);
  return { storage, empty: () => stores.clear() };
}

const quiet = () => vi.spyOn(console, "warn").mockImplementation(() => {});

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

describe("the language for the service worker", () => {
  it("is that of the last page that started", async () => {
    browserWithCaches();
    await leaveLanguage("de");
    await leaveLanguage("it");
    expect(await leftLanguage()).toBe("it");
  });

  it("is that of the browser when no page left one, or a refresh emptied the caches", async () => {
    const { empty } = browserWithCaches();
    expect(await leftLanguage()).toBe(browserLanguage());
    await leaveLanguage("it");
    empty();
    expect(await leftLanguage()).toBe("en");
  });

  it("is that of the browser when the cache cannot be read", async () => {
    const warn = quiet();
    vi.stubGlobal("caches", { match: () => Promise.reject(new Error("broken")) });
    expect(await leftLanguage()).toBe("en");
    expect(warn).toHaveBeenCalledOnce();
  });

  it("does not wait for ever", async () => {
    quiet();
    vi.useFakeTimers();
    vi.stubGlobal("caches", { match: () => new Promise(() => {}) });
    const read = leftLanguage();
    await vi.advanceTimersByTimeAsync(LANGUAGE_READ_MS);
    expect(await read).toBe("en");
  });

  it("costs the page nothing when there is no cache, or it is full", async () => {
    const warn = quiet();
    await leaveLanguage("it");
    expect(warn).not.toHaveBeenCalled();
    vi.stubGlobal("caches", { open: () => Promise.reject(new Error("full")) });
    await leaveLanguage("it");
    expect(warn).toHaveBeenCalledOnce();
  });

  it("is written by the start of a page: the choice of the person", async () => {
    browserWithCaches();
    localStorage.setItem("cicchetto.language", "it");
    vi.resetModules();
    await import("../lib/i18n");
    await vi.waitFor(async () => expect(await leftLanguage()).toBe("it"));
  });
});
