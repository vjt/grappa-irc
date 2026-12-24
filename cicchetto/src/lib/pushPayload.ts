// Pure helpers for the cic service-worker's push handler.
// Push notifications cluster B2 (2026-05-14).
//
// Extracted from `service-worker.ts` so vitest can exercise the
// payload narrower + URL-match logic without instantiating the
// full ServiceWorkerGlobalScope (workbox-precaching imports a
// `self.__WB_MANIFEST` that doesn't exist outside the SW build).
//
// Mirrors the `lib/wireNarrow.ts` precedent: leaf module, pure
// functions, dedicated vitest. The SW imports from here at runtime;
// no SW APIs are touched.

import { NOTIFICATION_BADGE, NOTIFICATION_ICON } from "./pwaIcons";

/**
 * Wire shape for a Web Push payload (server → cic SW).
 *
 * `title` and `body` are finished English sentences. `event` and `args`
 * are the same sentence as a code and its names, which `pushWords.ts`
 * turns into the language of the page (issue 362).
 *
 * Mirrors `Grappa.Push.Payload.t()` (lib/grappa/push/payload.ex).
 */
export type PushPayload = {
  title: string;
  body: string;
  tag: string;
  url: string;
  // PWA icon-badge count (door #1, 2026-06-21). Optional: an older
  // server omits it, in which case the SW leaves the home-screen icon
  // badge untouched. `0` is meaningful — it CLEARS the badge.
  badge?: number;
  // Optional: a private message has no words of ours, and a server below
  // protocol 70 sends neither. A string and not a union, so that an event
  // this bundle does not know still shows, in English.
  event?: string;
  args?: Readonly<Record<string, string>>;
};

const isTexts = (raw: unknown): raw is Record<string, string> =>
  typeof raw === "object" &&
  raw !== null &&
  Object.values(raw).every((value) => typeof value === "string");

/**
 * Defensive runtime narrower — server emits the typed shape, but a
 * stale SW running against a future server with an additional
 * payload field shouldn't reject the whole notification. We require
 * only the four fields we render and return null on any mismatch.
 *
 * Per `feedback_no_silent_drops_*`: callers MUST log the reject
 * (the SW does so via console.warn).
 */
export function narrowPushPayload(raw: unknown): PushPayload | null {
  if (typeof raw !== "object" || raw === null) return null;
  const obj = raw as Record<string, unknown>;
  if (typeof obj.title !== "string") return null;
  if (typeof obj.body !== "string") return null;
  if (typeof obj.tag !== "string") return null;
  if (typeof obj.url !== "string") return null;
  const payload: PushPayload = { title: obj.title, body: obj.body, tag: obj.tag, url: obj.url };
  // `badge` is optional + additive — a missing / malformed value simply
  // leaves the field unset (SW skips the icon update) rather than
  // rejecting the whole notification.
  if (typeof obj.badge === "number" && Number.isFinite(obj.badge) && obj.badge >= 0) {
    payload.badge = Math.floor(obj.badge);
  }
  // The same for the two that only translate: malformed, they are dropped.
  if (typeof obj.event === "string") payload.event = obj.event;
  if (isTexts(obj.args)) payload.args = obj.args;
  return payload;
}

/**
 * UX-6-J — deep-link target parser.
 *
 * Extracts the (networkSlug, channelName, kind) tuple from the URL
 * shape that `Grappa.Push.Payload.build_url/2` writes:
 * `/?network=<slug>&channel=<percent-encoded>`. Accepts either an
 * absolute URL (the SW client.url shape) or a relative path (the
 * payload.url shape stored in the notification data).
 *
 * `kind` discriminator follows RFC 2812 channel-name sigils
 * `#`, `&`, `!`, `+` (`canonicalChannel` in lib/channelKey.ts) —
 * starts-with-sigil ⇒ `"channel"`, otherwise ⇒ `"query"` (DM target),
 * or `"encrypted"` when the link carries `e2e=1` (issue 2515:
 * `build_e2e/2`'s encrypted message, whose window is the encrypted query
 * with the nick, not the plaintext one). A channel stays a channel under
 * `e2e=1`: there is no encrypted channel to open.
 * Server / list / mentions / home / admin pseudo-windows never carry
 * push payloads.
 *
 * Returns null on any shape mismatch (missing param, empty value,
 * unparseable URL). Callers route to a no-op fallback so a stale SW
 * or future payload format change degrades to "click does nothing"
 * rather than crashing the SPA.
 */
export type PushTarget = {
  networkSlug: string;
  channelName: string;
  kind: "channel" | "query" | "encrypted";
};

/**
 * Build the `NotificationOptions` the SW passes to
 * `self.registration.showNotification(payload.title, ...)`.
 *
 * Extracted from `service-worker.ts` (per this module's precedent) so
 * vitest can assert the notification `icon`/`badge` without instantiating
 * the SW global scope. Both paths come from `pwaIcons.ts` — S18: they
 * previously hardcoded `/icons/icon-192.png`, a 404 path (icons are served
 * at root) that rendered the blank glyph.
 *
 * `icon` and `badge` are DIFFERENT assets (#1906). `icon` is the large
 * full-colour image; `badge` is the small status-bar glyph that Android
 * renders as an alpha mask, so it must be a transparent silhouette — the
 * full-bleed opaque icon aliased there painted a solid white square.
 */
export function pushNotificationOptions(payload: PushPayload): NotificationOptions {
  return {
    body: payload.body,
    tag: payload.tag,
    icon: NOTIFICATION_ICON,
    badge: NOTIFICATION_BADGE,
    data: { url: payload.url },
  };
}

export function parsePushTargetUrl(rawUrl: string): PushTarget | null {
  let url: URL;
  try {
    url = new URL(rawUrl, "https://placeholder.invalid");
  } catch {
    return null;
  }
  const networkSlug = url.searchParams.get("network");
  const channelName = url.searchParams.get("channel");
  if (networkSlug === null || networkSlug.length === 0) return null;
  if (channelName === null || channelName.length === 0) return null;
  const first = channelName.charCodeAt(0);
  // 0x23 #, 0x26 &, 0x21 !, 0x2B + — RFC 2812 chanstring sigils.
  const isChannel = first === 0x23 || first === 0x26 || first === 0x21 || first === 0x2b;
  const encrypted = url.searchParams.get("e2e") === "1";
  return {
    networkSlug,
    channelName,
    kind: isChannel ? "channel" : encrypted ? "encrypted" : "query",
  };
}
