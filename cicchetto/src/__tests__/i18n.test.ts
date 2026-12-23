import { afterEach, describe, expect, it, vi } from "vitest";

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

type Loose = {
  t: (key: string, args?: Record<string, string | number>) => string;
  rich: (key: string, args?: Record<string, unknown>) => unknown;
};

const browserIn = (...languages: string[]) => {
  vi.spyOn(navigator, "languages", "get").mockReturnValue(languages);
};
const stored = (language: string) => localStorage.setItem("cicchetto.language", language);

/** The module as a page start evaluates it, on the small catalogue. */
async function start(
  italian: () => { default: typeof ITALIAN } = () => ({ default: ITALIAN }),
): Promise<Loose> {
  vi.resetModules();
  vi.doMock("../locales/en", () => ({ default: ENGLISH }));
  vi.doMock("../locales/it.po", italian);
  return (await import("../lib/i18n")) as unknown as Loose;
}

afterEach(() => {
  vi.doUnmock("../locales/en");
  vi.doUnmock("../locales/it.po");
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  document.documentElement.lang = "";
});

describe("the language of the page", () => {
  it("is English for an Italian browser: Italian is not complete yet", async () => {
    browserIn("it-IT", "it", "en");
    const { t } = await start();
    expect(t("submit")).toBe("Log in");
    expect(document.documentElement.lang).toBe("en");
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
    expect((await start()).t("submit")).toBe("Log in");
    expect(document.documentElement.lang).toBe("en");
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
