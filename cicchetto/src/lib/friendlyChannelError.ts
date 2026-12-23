import type { ChannelPushError } from "./api";
import { t } from "./i18n";
import type { ErrorJSONChannelErrorToken } from "./wireTypes";

// Issue #62: channel-push rejections (`ChannelPushError`) were swallowed by
// compose.ts into a bare "send failed", hiding the real reason. The live
// incident: a visitor's `/away` surfaced "Send failed" with no clue it was a
// server rejection (`visitor_no_away`, since removed). This is the
// channel-push sibling of `friendlyApiError` (REST): one closed-union
// token → human copy module. Per `feedback_no_localized_strings_server_side`
// cic owns the human copy for every typed server error.
//
// Codes are the `error:` wire tokens emitted by the user-level
// `GrappaChannel.handle_in` arms (and `AdminChannel.join`) that cicchetto
// pushes WITH a reply and awaits — `/away`, the ops verbs, the watchlist
// verbs, `resolve_userhost`, `open_query_window`, topic set, etc.
//
// #411 D6b — the union is GENERATED, not hand-listed.
// `ErrorJSONChannelErrorToken` comes from `mix grappa.gen_wire_types` reading
// `GrappaWeb.ErrorJSON.channel_error_token` — the server's authoritative
// channel-push wire-token set. The ONLY hand-kept structure is `COPY` below
// (product). Adding a server-side token: the codegen widens the union,
// `satisfies Record` is a `tsc` failure until `COPY` has it, and you ship the
// vitest row. Ruling: "ogni cazzo di errore deve avere un copy" (#411). A
// token the server no longer emits (e.g. `visitor_no_away`) drops out of the
// union, and its dead entry becomes a `tsc` error too. The `!isKnownCode`
// fallback to `err.message` is a DRIFT guard (server ahead of codegen /
// off-contract string), not the home of un-localized tokens.

function isKnownCode(code: string): code is ErrorJSONChannelErrorToken {
  return Object.hasOwn(COPY, code);
}

// #630 — the coarse per-subject request budget (spanning every WS verb +
// every REST write) refuses an over-budget frame with the `rate_limited`
// token — the WS twin of the send door's HTTP 429. To the user it is the
// SAME "slow down" signal, just across all verbs rather than just sends,
// so it reuses the send-throttle copy. Exported so `friendlyError.ts`'s
// REST `ApiError` `rate_limited` arm shares ONE string (implement once).
export const SEND_THROTTLED_COPY = t("channelError.youreSendingToo");

export function friendlyChannelError(err: ChannelPushError): string {
  if (!isKnownCode(err.code)) return err.message;
  return COPY[err.code];
}

const COPY = {
  // The `(subject, network)` has no live `Session.Server` — e.g. a
  // visitor whose session hasn't connected, or a network that's parked.
  no_session: t("channelError.noSession"),
  // `/away` (bare, to clear) issued while not in `:away_explicit` —
  // mirrors `Session.unset_explicit_away/2`'s `{:error, :not_explicit}`.
  not_explicit: t("channelError.notExplicit"),
  network_not_found: t("channelError.networkNotFound"),
  user_not_found: t("channelError.userNotFound"),
  // The away reason contained CR/LF/NUL — rejected at the IRC framing
  // boundary by `Identifier.safe_line_token?/1`.
  invalid_reason: t("channelError.invalidReason"),
  // `Identifier.valid_channel?/1` rejected the channel token.
  invalid_channel: t("channelError.invalidChannel"),
  // `Identifier.wire_nick?/1` rejected a nick token (op/deop/voice/
  // devoice/kick target).
  invalid_nick: t("channelError.invalidNick"),
  // `Identifier.safe_line_token?/1` rejected the ban mask (empty or
  // CR/LF/NUL).
  invalid_mask: t("channelError.invalidMask"),
  // A free-form token (kick reason, umode/mode string) contained
  // CR/LF/NUL — rejected at the IRC framing boundary.
  invalid_line: t("channelError.invalidLine"),
  // issue 2728 — refused before anything was sent: the session is up but
  // the network has not registered us yet (no 001). The same command
  // works once the connection completes.
  not_registered: t("channelError.notRegistered"),
  // `Session.send_*` hit a dead upstream socket (no_socket / closed /
  // :inet.posix()). The bouncer is up but the IRC link is down.
  upstream_unavailable: t("channelError.upstreamUnavailable"),
  // `BodyLimit.check/1` rejected an oversize kick reason / mode string
  // before it reached the upstream write.
  body_too_large: t("channelError.tooLarge"),
  // #364 H (S5) — `/hilight del <pattern>` where the pattern isn't in
  // the keyword watchlist (`watchlist_del` → `{:error, :not_found}`).
  // An ordinary user action, so it needs friendly copy — distinct from
  // friendlyApiError's REST `not_found` ("network or resource").
  not_found: t("channelError.notFound"),
  // #364 H (S5) — the `user_settings` write behind `/hilight add|del`
  // failed, or the server refused the pattern
  // (`add_highlight_pattern` / `remove_highlight_pattern` → `{:error, _}`).
  // A state-changing verb MUST NOT report a raw token.
  save_failed: t("channelError.saveFailed"),
  // #513b — a second /links issued while one is still in flight is
  // refused (rather than clobbering the un-keyed topology accumulator and
  // silently dropping the first bundle). The in-flight request's map is
  // still coming; the user just retries once it lands.
  links_in_flight: t("channelError.linksInFlight"),
  // #1251 — a channel list-mode query for a letter this network doesn't
  // advertise as type A (or one grappa knows no reply numerics for). cic
  // only offers the server-published set, so reaching this means the
  // network's 005 changed under an open modal — the honest answer is
  // that the list isn't there, not that something failed.
  unsupported_list_mode: t("channelError.unsupportedListMode"),

  // ── #411 D6b — the 8 previously-unmapped channel tokens (product copy,
  //    vetted by vjt). Same actionable-copy contract as the REST sibling.
  // Shared token, channel side — `GrappaChannel.join` authorize / the
  // `AdminChannel` catch-all rejected the topic for this subject.
  forbidden: t("channelError.forbidden"),
  // A malformed `visibility` / `away` payload (non-boolean, bad
  // `origin_window`) — a client bug, rejected at the boundary.
  invalid_payload: t("channelError.invalidPayload"),
  // `resolve_userhost` catch-all (e.g. the Session.Server mailbox timed
  // out past the call deadline). Degrade to a typed retry, not a crash.
  lookup_failed: t("channelError.lookupFailed"),
  // `resolve_userhost` miss — no cached userhost for that nick yet. The
  // fail-closed signal cic surfaces as "run /whois first" (the mask
  // builder needs the host).
  not_cached: t("channelError.notCached"),
  // `open_query_window` catch-all — the DM-window upsert failed.
  open_failed: t("channelError.openFailed"),
  // `topic_set` catch-all — the topic change couldn't be persisted.
  persist_failed: t("channelError.persistFailed"),
  // Terminal `handle_in` catch-all — an unknown frame name or a known
  // event with a wrong-typed field (a client/version-mismatch bug).
  unknown_event: t("channelError.unknownEvent"),
  // `GrappaChannel.join` / `AdminChannel.join` on an unrecognized topic.
  unknown_topic: t("channelError.unknownTopic"),

  // ── #523 / #518 — the WS sibling of `open_failed`. `close_query_window`
  //    couldn't ride out a sustained transient SQLite busy (the DM-window
  //    delete exhausted its BusyRetry budget → `{:error, :db_unavailable}`
  //    → the `close_failed` reply). Non-fatal: the socket stays open and the
  //    user just retries.
  close_failed: t("channelError.closeFailed"),

  // ── #581 — /recover ("recover my identity") push rejections. The
  //    visitor-only guard emits the shared `forbidden` token (handled
  //    above), so only these three are recover-specific.
  // The visitor has no recoverable credential (no stored NickServ
  // secret) — `handle_call(:recover_identity)` never blind-IDENTIFYs
  // (#561 pt3). Also the unconditional "nothing to do" outcome.
  nothing_to_recover: t("channelError.nothingToRecover"),
  // The session already holds `+r`, so there's nothing to reclaim.
  already_identified: t("channelError.alreadyIdentified"),
  // A recover sequence is already armed for this session (one FSM per
  // session — `{:error, :in_progress}`).
  recovery_in_progress: t("channelError.recoveryInProgress"),
  // #630 — over the coarse per-subject request budget. Same "slow
  // down" meaning as the send door's 429; reuse its copy (SSOT above).
  rate_limited: SEND_THROTTLED_COPY,
} satisfies Record<ErrorJSONChannelErrorToken, string>;
