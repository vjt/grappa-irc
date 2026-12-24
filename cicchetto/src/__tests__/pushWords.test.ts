import { afterEach, describe, expect, it, vi } from "vitest";
import type { PushPayload } from "../lib/pushPayload";
import { inPageLanguage, type PushTexts, wordPush } from "../lib/pushWords";

// Issue 362 — a notification in the language of the page, or as it came.
const it_: PushTexts[string] = {
  "push.messageTitle": "{sender} su {channel}",
  "push.onNetwork": "su {network}",
  "push.online": "{nick} è online",
  "push.offline": "{nick} è offline",
  "push.encrypted": "messaggio cifrato",
  "push.encryptedRequest": "vuole iniziare una chat cifrata",
  "push.invite": "{nick} ti invita in {channel}",
};
const payload = (event: string | undefined, args?: Record<string, string>): PushPayload => ({
  title: "TITLE",
  body: "BODY",
  tag: "azzurra:x",
  url: "/?network=azzurra&channel=x",
  badge: 3,
  ...(event === undefined ? {} : { event }),
  ...(args === undefined ? {} : { args }),
});

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

describe("wordPush", () => {
  const names = { nick: "bob", sender: "bob", channel: "#rust", network: "azzurra" };

  it.each([
    ["message", "bob su #rust", "BODY"],
    ["online", "bob è online", "su azzurra"],
    ["offline", "bob è offline", "su azzurra"],
    ["encrypted", "TITLE", "messaggio cifrato"],
    ["encrypted_request", "TITLE", "vuole iniziare una chat cifrata"],
    ["invite", "bob ti invita in #rust", "su azzurra"],
  ])("words %s, and leaves what a person wrote", (event, title, body) => {
    const came = payload(event, names);
    expect(wordPush(came, it_)).toEqual({ ...came, title, body });
  });

  it("puts a name in as it is, also when it looks like a hole or a pattern", () => {
    const came = payload("invite", { nick: "{channel}", channel: "#$&", network: "n" });
    expect(wordPush(came, it_).title).toBe("{channel} ti invita in #$&");
  });

  it.each([
    ["a language that we do not have", payload("online", names), undefined],
    ["no event", payload(undefined), it_],
    ["an event newer than this bundle", payload("knocked", names), it_],
    ["an event with the name of a method", payload("toString", names), it_],
    ["no args", payload("online"), it_],
    ["a name that is missing", payload("online", { nick: "bob" }), it_],
    [
      "a name that every object has",
      payload("online", { nick: "bob" }),
      { ...it_, "push.onNetwork": "{constructor}" },
    ],
    [
      "a text that is not translated",
      payload("online", names),
      { "push.online": "{nick} è online" },
    ],
  ])("gives the payload as it came with %s", (_, came, texts) => {
    expect(wordPush(came, texts)).toEqual(came);
  });
});

describe("inPageLanguage", () => {
  const came = payload("encrypted", {});

  it("words it in the language that the page left", async () => {
    vi.stubGlobal("caches", { match: async () => new Response("it") });
    expect((await inPageLanguage(came, { it: it_ })).body).toBe("messaggio cifrato");
  });

  it("gives it as it came in English, and when the read breaks", async () => {
    vi.stubGlobal("caches", { match: async () => new Response("en") });
    expect(await inPageLanguage(came, { it: it_ })).toEqual(came);
    vi.spyOn(console, "warn").mockImplementation(() => {});
    vi.stubGlobal("caches", undefined);
    expect(await inPageLanguage(came, { it: it_ })).toEqual(came);
  });
});
