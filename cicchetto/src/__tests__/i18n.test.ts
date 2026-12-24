import { afterEach, describe, expect, it, vi } from "vitest";
import { BOOT_FETCH_TIMEOUT_MS } from "../lib/bootTimeout";

// Issue 362 — the module that gives every text. It reads the language once,
// when it is evaluated, so each case sets the browser up and then imports it.
//
// The catalogue of these cases is small on purpose: no screen has a plural yet.

const ENGLISH = {
  submit: "Log in",
  unread: { one: "{n} unread message", other: "{n} unread messages" },
  joined: "* {nick} has joined {channel}",
  englishOnly: "Only in English",
};
const ITALIAN = {
  submit: "Accedi",
  unread: { one: "{n} messaggio non letto", other: "{n} messaggi non letti" },
  joined: "* in {channel} è entrato {nick}",
};

type Italian = { default: typeof ITALIAN };
type Loose = {
  formatNumber: (n: number) => string;
  formatPlain: (n: number) => string;
  formatList: (items: readonly string[]) => string;
  t: (key: string, args?: Record<string, string | number>) => string;
  rich: (key: string, args?: Record<string, unknown>) => unknown;
  storedLanguage: () => string;
  languageChanged: () => boolean;
};

const browserIn = (...languages: string[]) => {
  vi.spyOn(navigator, "languages", "get").mockReturnValue(languages);
};
const stored = (language: string) => localStorage.setItem("cicchetto.language", language);

/** The module as a page start evaluates it, on the small catalogue. */
async function start(
  italian: () => Italian | Promise<Italian> = () => ({ default: ITALIAN }),
): Promise<Loose> {
  vi.resetModules();
  vi.doMock("../locales/en", () => ({ default: ENGLISH }));
  vi.doMock("../locales/it.po", italian);
  // French has a file and no translation in it.
  vi.doMock("../locales/fr.po", () => ({ default: {} }));
  return (await import("../lib/i18n")) as unknown as Loose;
}

afterEach(() => {
  vi.useRealTimers();
  vi.doUnmock("../locales/en");
  vi.doUnmock("../locales/it.po");
  vi.doUnmock("../locales/fr.po");
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  document.documentElement.lang = "";
});

describe("the language of the page", () => {
  it.each([
    [["it-IT", "it", "en"], "it", "Accedi"],
    [["pt-BR", "it"], "it", "Accedi"],
    [["en-GB", "it"], "en", "Log in"],
    [["pt-BR", "pt"], "en", "Log in"],
    [[], "en", "Log in"],
  ])("is, for a browser in %j, %s", async (languages, lang, submit) => {
    browserIn(...languages);
    const { t } = await start();
    expect(t("submit")).toBe(submit);
    expect(document.documentElement.lang).toBe(lang);
  });

  it("is the stored one when we have it, whatever the browser says", async () => {
    browserIn("en-GB");
    stored("it");
    const { t } = await start();
    expect(t("submit")).toBe("Accedi");
    expect(document.documentElement.lang).toBe("it");
  });

  it("is English when English is stored", async () => {
    browserIn("it-IT");
    stored("en");
    expect((await start()).t("submit")).toBe("Log in");
  });

  it.each(["auto", "xx", "", "../en/index"])("treats a stored %j as no choice", async (value) => {
    browserIn("it-IT");
    stored(value);
    expect((await start()).t("submit")).toBe("Accedi");
    expect(document.documentElement.lang).toBe("it");
  });

  it("is still decided when the browser blocks the storage", async () => {
    vi.stubGlobal("localStorage", {
      getItem: () => {
        throw new DOMException("denied", "SecurityError");
      },
    });
    expect((await start()).t("submit")).toBe("Log in");
  });

  it("is still decided when there is no storage", async () => {
    vi.stubGlobal("localStorage", undefined);
    expect((await start()).t("submit")).toBe("Log in");
  });

  it("becomes English, with a warning, when its file does not load", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    stored("it");
    const { t } = await start(() => {
      throw new Error("no network");
    });
    expect(t("submit")).toBe("Log in");
    expect(t("unread", { n: 1234 })).toBe("1,234 unread messages");
    expect(document.documentElement.lang).toBe("en");
    expect(warn).toHaveBeenCalledOnce();
  });

  describe("when its file is slow", () => {
    // The start up to the point where it waits for the file.
    const startAndWait = async () => {
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      stored("it");
      let answer = (_: Italian): void => {};
      const file = new Promise<Italian>((resolve) => {
        answer = resolve;
      });
      const started = start(() => file);
      // Not `vi.waitUntil`: it moves the fake clock by itself.
      while (vi.getTimerCount() === 0) await new Promise((resolve) => setImmediate(resolve));
      return { started, answer };
    };

    it("becomes English when the file never comes, and stays English if it comes later", async () => {
      const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
      const { started, answer } = await startAndWait();
      let running = false;
      void started.then(() => {
        running = true;
      });
      await vi.advanceTimersByTimeAsync(BOOT_FETCH_TIMEOUT_MS - 1);
      expect(running).toBe(false);
      await vi.advanceTimersByTimeAsync(1);
      const { t, storedLanguage, languageChanged } = await started;
      answer({ default: ITALIAN });
      await vi.advanceTimersByTimeAsync(0);
      expect(t("submit")).toBe("Log in");
      expect(document.documentElement.lang).toBe("en");
      expect(warn).toHaveBeenCalledOnce();
      // The choice stands for the next start, and is no reason for a notice.
      expect(storedLanguage()).toBe("it");
      expect(languageChanged()).toBe(false);
    });

    it("is that language when the file comes in time, and no timer is left", async () => {
      const { started, answer } = await startAndWait();
      await vi.advanceTimersByTimeAsync(BOOT_FETCH_TIMEOUT_MS - 1);
      answer({ default: ITALIAN });
      expect((await started).t("submit")).toBe("Accedi");
      expect(vi.getTimerCount()).toBe(0);
    });
  });

  it("sets no timer for English, which waits for nothing", async () => {
    const timer = vi.spyOn(globalThis, "setTimeout");
    await start();
    expect(timer.mock.calls.filter(([, ms]) => ms === BOOT_FETCH_TIMEOUT_MS)).toEqual([]);
  });
});

describe("the texts", () => {
  it("fills the holes in the order of the translation", async () => {
    stored("it");
    const { t } = await start();
    expect(t("joined", { nick: "alice", channel: "#x" })).toBe("* in #x è entrato alice");
  });

  it("takes the plural form and the digits of the language", async () => {
    stored("it");
    const { t } = await start();
    expect(t("unread", { n: 1 })).toBe("1 messaggio non letto");
    expect(t("unread", { n: 12345 })).toBe("12.345 messaggi non letti");
    // Italian has a form of its own from a million, which no `.po` file has.
    expect(t("unread", { n: 1_000_000 })).toBe("1.000.000 messaggi non letti");
  });

  it("shows in English a text that the language does not have", async () => {
    stored("it");
    expect((await start()).t("englishOnly")).toBe("Only in English");
  });

  it("takes the English plural form of a text that shows in English", async () => {
    stored("fr");
    const { t } = await start();
    expect(document.documentElement.lang).toBe("fr");
    // For French zero is singular.
    expect(t("unread", { n: 0 })).toBe("0 unread messages");
    expect(t("unread", { n: 1 })).toBe("1 unread message");
  });

  it("writes a number that comes as digits as it is, and still picks its plural", async () => {
    stored("it");
    const { t } = await start();
    expect(t("unread", { n: "12345" })).toBe("12345 messaggi non letti");
    expect(t("unread", { n: "1" })).toBe("1 messaggio non letto");
  });

  it("keeps a component whole in its hole", async () => {
    stored("it");
    const nick = document.createElement("b");
    const { rich } = await start();
    expect(rich("joined", { nick, channel: "#x" })).toEqual([
      "* in ",
      "#x",
      " è entrato ",
      nick,
      "",
    ]);
  });

  it("leaves a value that looks like a hole alone", async () => {
    const { t } = await start();
    expect(t("joined", { nick: "{channel}", channel: "#x" })).toBe("* {channel} has joined #x");
  });
});

describe("what depends on the language and is no sentence", () => {
  it.each([
    ["en", "12,345", "12345.6", "a", "a and b", "a, b and c"],
    ["it", "12.345", "12345,6", "a", "a e b", "a, b e c"],
    ["fr", "12\u202f345", "12345,6", "a", "a et b", "a, b et c"],
    ["es", "12.345", "12345,6", "a", "a y b", "a, b y c"],
    ["de", "12.345", "12345,6", "a", "a und b", "a, b und c"],
  ])("numbers and lists in %s", async (language, grouped, plain, one, two, three) => {
    stored(language);
    const { formatNumber, formatPlain, formatList } = await start();
    expect(formatNumber(12345)).toBe(grouped);
    expect(formatPlain(12345.6)).toBe(plain);
    expect(formatList(["a"])).toBe(one);
    expect(formatList(["a", "b"])).toBe(two);
    expect(formatList(["a", "b", "c"])).toBe(three);
  });
});

// The checks are the `@ts-expect-error` lines: `tsc` refuses one when the call
// under it compiles. The calls also run, to show that none of them throws.
it("does not compile a wrong key, a wrong hole or a component in a string", async () => {
  vi.resetModules();
  const { t, rich } = await import("../lib/i18n");
  t("login.verify");
  t("login.passkeySignDidnt", { reason: "Cancelled." });
  rich("login.passkeySignDidnt", { reason: document.createElement("b") });
  // @ts-expect-error no such key
  expect(t("login.verifyy")).toBe("login.verifyy");
  // @ts-expect-error the hole is missing
  t("login.passkeySignDidnt");
  // @ts-expect-error the hole has another name
  t("login.passkeySignDidnt", { reeson: "Cancelled." });
  // @ts-expect-error this text has no holes
  t("login.verify", { reason: "Cancelled." });
  // @ts-expect-error a component does not fit in a string
  t("login.passkeySignDidnt", { reason: document.createElement("b") });
});
