import type { Key } from "./i18n";
import { leftLanguage } from "./languages";
import type { PushPayload } from "./pushPayload";

// Issue 362 — a notification in the language of the page. The server sends it in
// English, whole, with the event and its names beside. A notification must
// always show, so whatever is missing gives the payload as it came.

/** The `push.*` texts of each language but English, which is what the server sends. */
export type PushTexts = Readonly<Record<string, Readonly<Record<string, string>>>>;

// `Grappa.Push.Payload`'s `event` type, one line for each: PayloadTest reads the
// keys here and holds the two lists equal. A half that is not named is not ours:
// a nick, or what a person wrote.
const WORDS = {
  message: { title: "push.messageTitle" },
  online: { title: "push.online", body: "push.onNetwork" },
  offline: { title: "push.offline", body: "push.onNetwork" },
  encrypted: { body: "push.encrypted" },
  encrypted_request: { body: "push.encryptedRequest" },
  invite: { title: "push.invite", body: "push.onNetwork" },
} satisfies Readonly<Record<string, { readonly title?: Key; readonly body?: Key }>>;

const isKnown = (event: string | undefined): event is keyof typeof WORDS =>
  event !== undefined && Object.hasOwn(WORDS, event);

/** `payload` with our words from `texts`, or as it came when one text or one name is missing. */
export function wordPush(payload: PushPayload, texts: PushTexts[string] | undefined): PushPayload {
  if (texts === undefined || !isKnown(payload.event)) return payload;
  const args = new Map(Object.entries(payload.args ?? {}));
  const worded = { ...payload };
  for (const [half, key] of Object.entries(WORDS[payload.event])) {
    const text = texts[key];
    if (text === undefined) return payload;
    const pieces = text.split(/\{(\w+)\}/).map((piece, i) => (i % 2 ? args.get(piece) : piece));
    if (pieces.includes(undefined)) return payload;
    worded[half as "title" | "body"] = pieces.join("");
  }
  return worded;
}

/** The same in the language that the page left. It never rejects. */
export async function inPageLanguage(payload: PushPayload, texts: PushTexts): Promise<PushPayload> {
  try {
    return wordPush(payload, texts[await leftLanguage()]);
  } catch (error) {
    console.warn("push.handler: shown in English:", error);
    return payload;
  }
}
