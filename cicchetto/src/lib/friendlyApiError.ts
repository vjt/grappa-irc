import { ApiError } from "./api";
import { formatBytes } from "./formatBytes";
import { t } from "./i18n";
import type { ErrorJSONRestErrorToken } from "./wireTypes";

// U-3 (UD3): single closed-union typed-error → human copy module.
// Pre-U-3 the mapping lived only in `Login.tsx`'s local `friendlyMessage`;
// every other ApiError surface (ComposeBox, admin tabs, /connect via
// the compose box's slash-command path) leaked the raw wire token
// (`network_busy`, `too_many_sessions`, ...) into operator-visible
// alerts. Per `feedback_no_localized_strings_server_side` cic owns the
// human-readable copy for every typed error from the server.
//
// The match is on `err.code` only — the snake_case A7 envelope token
// emitted by FallbackController (see `lib/grappa_web/controllers/
// fallback_controller.ex` moduledoc).
//
// #411 D6b — the union is GENERATED, not hand-listed. `ErrorJSONRestErrorToken`
// comes from `mix grappa.gen_wire_types` reading
// `GrappaWeb.ErrorJSON.rest_error_token` — the server's authoritative REST
// wire-token set, so there is no hand-picked subset of tokens "cic knows how
// to localize". The ONLY hand-maintained structure is `COPY` below (which is
// product). Adding a server-side error means: the codegen widens the union,
// `satisfies Record` is a `tsc` failure until `COPY` has the token, and you
// ship the vitest matrix row. Ruling: "ogni cazzo di errore deve avere un
// copy" (#411).
//
// The `!isKnownCode` fallback to `err.message` (the ApiError's
// `<status> <code>` string) is a DRIFT guard, not a home for un-localized
// tokens: it fires only if the server emits a token newer than the last
// codegen run (the generated union is stale) or an off-contract string, and
// stays loud so that drift is operator-visible rather than silently swallowed.
// Tests in `__tests__/friendlyApiError.test.ts` enumerate every token so a
// server-side rename surfaces here, not in a phantom UX bug.

function isKnownCode(code: string): code is ErrorJSONRestErrorToken {
  return Object.hasOwn(COPY, code);
}

export function friendlyApiError(err: ApiError): string {
  if (!isKnownCode(err.code)) return err.message;
  const copy: Copy = COPY[err.code];
  return typeof copy === "string" ? copy : copy(err);
}

// #726 — a `catch` block holds an `unknown`, and every pane that renders one
// answers the same question: what copy does the user get? The two account
// -security panes answered it differently. `TotpSettings` narrowed on
// `ApiError`; `PasskeySettings` printed `value.message`, which for an
// `ApiError` is the literal `${status} ${code}` — the raw wire token this
// module exists to keep off the screen. One definition, three arms:
//
//   ApiError → the localized copy above (never `.message`, never the token)
//   Error    → its own message; a WebAuthn/DOMException rejection already
//              carries browser-authored human text, and `String(err)` would
//              prefix it with a useless "Error: "
//   anything → `String(value)`, so a non-Error throw is still loud
//
// DELIBERATELY not folded into `friendlyError` (lib/friendlyError.ts): that
// one is the SEND door's dispatcher — it overrides `rate_limited` with the
// throttle copy and collapses every untyped throw to "send failed", both of
// which would be wrong here (a cancelled passkey ceremony must keep its own
// message). Same verb, different domain.
export function errorMessage(value: unknown): string {
  if (value instanceof ApiError) return friendlyApiError(value);
  if (value instanceof Error) return value.message;
  return String(value);
}

// #943 — the per-field walk over the 422 envelope's `field_errors`, lifted
// out of the `validation_failed` arm below so it has exactly one
// implementation. Returns `"name: too short; password: is required"` or
// `null` when the key is absent, not an object, or carries no usable message
// — callers decide what a `null` degrades to.
export function fieldErrorSummary(err: ApiError): string | null {
  const fieldErrors = err.info.field_errors;
  if (fieldErrors === null || typeof fieldErrors !== "object") return null;
  const parts: string[] = [];
  for (const [field, msgs] of Object.entries(fieldErrors as Record<string, unknown>)) {
    if (Array.isArray(msgs) && msgs.length > 0) parts.push(`${field}: ${msgs.join(", ")}`);
  }
  return parts.length > 0 ? parts.join("; ") : null;
}

// #943 — the ADMIN-CONSOLE counterpart to `errorMessage`, and deliberately
// its opposite policy: the admin tabs render the raw wire token, because
// that is what an operator debugging a 422 wants to see (the written rule
// lives at `AdminSettingsTab.tsx` lines 33-35, and all 8 tabs follow it).
// The token alone, though, throws away the only text that says WHAT to type
// instead — the changeset's per-field message. So: token first, detail
// appended, and a payload without `field_errors` degrades to exactly the
// bare token rendered before this existed.
//
// `fallback` is for the non-`ApiError` throw (network/parse failure), where
// there is no wire token at all — each call site names its own verb.
export function operatorApiError(value: unknown, fallback: string): string {
  if (!(value instanceof ApiError)) return fallback;
  const detail = fieldErrorSummary(value);
  return detail === null ? value.code : `${value.code} — ${detail}`;
}

// A sentence, or what makes one when the answer carries a detail.
type Copy = string | ((err: ApiError) => string);

const COPY = {
  invalid_credentials: t("apiError.invalidCredentials"),
  invalid_two_factor: t("apiError.invalidTwoFactor"),
  two_factor_challenge_expired: t("apiError.twoFactorChallengeExpired"),
  already_enabled: t("apiError.alreadyEnabled"),
  // #696 — 409 from `PasskeyController.delete/2`: this is the LAST
  // passkey and passkey sign-in is still enabled, so removing it would
  // lock the account out. Name both exits — a bare refusal reads as a
  // dead end.
  passkey_required: t("apiError.passkeyRequired"),
  // 409 — the mirror of `passkey_required`: a ceremony was asked for by
  // an account holding no credential to answer it with. Name the exit;
  // the account is one registration away from the thing it asked for.
  passkey_not_configured: t("apiError.passkeyNotConfigured"),
  // U-3 (UD3): ip_cap_exceeded — this source IP already holds
  // its allotted session(s) for this network (`max_per_ip`,
  // default 1). The operator's recourse is to disconnect the
  // existing session on this device OR open from a different
  // device. Distinct from `network_busy`, which is a
  // network-wide capacity exhaustion (different operator action).
  too_many_sessions: t("apiError.tooManySessions"),
  network_busy: t("apiError.networkBusy"),
  network_unreachable: ({ info }) =>
    typeof info.retry_after === "number"
      ? t("apiError.networkUnreachable", { n: `${info.retry_after}` })
      : t("apiError.networkUnreachableWe"),
  // U-2 (UD7): three typed timeout phases, mapped per-phase to actionable
  // operator copy. `connect_timeout` = TCP/TLS handshake didn't complete
  // within the inner budget (3s default) — likely transient routing
  // hiccup, retry fast. `welcome_timeout` = handshake succeeded but the
  // upstream's NICK/USER → 001 RPL_WELCOME chain stalled (Bahamut rDNS
  // is the canonical wild-world case) — upstream is slow/overloaded,
  // wait longer. `probe_timeout` = the outer budget tripped before the
  // inner ones; that's a server-side budget-arithmetic bug, not a
  // user-actionable failure.
  connect_timeout: t("apiError.connectTimeout"),
  welcome_timeout: t("apiError.welcomeTimeout"),
  probe_timeout: t("apiError.probeTimeout"),
  // Server-side captcha-verification outage OR any other server-side
  // dependency-degradation 503. Bucket G H1 history:
  // `captcha_provider_unavailable` arm shadowed this case at the
  // call sites that translated the server contract — but the server
  // never emits that literal wire token, so the dead arm gave silent
  // UX degradation. One arm, one contract.
  service_degraded: t("apiError.serviceDegraded"),
  // #523 / #518 — a web-reachable write exhausted its BusyRetry budget
  // against a transient SQLITE_BUSY (single-writer contention), so the
  // FallbackController surfaces a typed 503 (retry-after 1) instead of an
  // opaque 500 raise. Very short-lived; the client just retries.
  db_unavailable: t("apiError.dbUnavailable"),
  captcha_failed: t("apiError.captchaFailed"),
  // Reached only via the disabled-provider routing in Login's
  // handleError (operator demanded captcha but wired no provider)
  // — every other captcha_required path branches into the widget
  // mount.
  captcha_required: t("apiError.captchaRequired"),
  // #152 — login-Advanced / settings ident failed shape validation
  // (over 10 chars, illegal char, or a residual `~` after strip).
  malformed_ident: t("apiError.malformedIdent"),
  // T32 — `/connect <network>` against a credential that's not in
  // `:parked` or `:failed` state, OR `/disconnect` against an
  // already-disconnected network. Compose-box-time error.
  not_connected: t("apiError.notConnected"),
  // issue 2728 — 503: the session refused an IRC verb before anything was
  // sent, because the network has not registered us yet (no 001). Not
  // `upstream_unreachable`: nothing failed, and the same request works
  // once the connection completes.
  not_registered: t("apiError.notRegistered"),
  // M-9a — DNS / TCP-level reach failure for a network the operator
  // tried to /connect. Distinct from `network_unreachable`
  // (server-side circuit-breaker) — this is a per-request connect
  // failure, not a cooldown.
  upstream_unreachable: t("apiError.upstreamUnreachable"),
  // Three sources surface this same 409 envelope:
  // - #40: the login registration nick ladder spent on 433
  //   ERR_NICKNAMEINUSE (the chosen nick is already on the upstream);
  // - issue 2673: the same ladder spent on a 437 ERR_UNAVAILRESOURCE
  //   naming our nick. Here nobody is using the nick: it is reserved
  //   (IRCnet nick delay, a solanum nick-delay hold);
  // - a visitor `/nick` rename colliding with another visitor row.
  // The copy must be TRUE for all three, so it says "isn't available",
  // never "in use": nobody holds a 437 nick (issue 2679, vjt's option
  // b). And it is actionable for all three: pick another nick.
  nick_in_use: t("apiError.nickInUse"),
  forbidden: t("apiError.forbidden"),
  not_found: t("apiError.notFound"),
  bad_request: t("apiError.badRequest"),
  internal: t("apiError.internal"),
  // Cic M3 reviewer fix: `Plugs.Authn` 401 envelope. In practice
  // `setOn401Handler` (api.ts) typically clears the bearer +
  // reroutes to /login before this arm runs, but any surface that
  // surfaces the ApiError directly (e.g. test/debug consoles, or
  // a future surface that opts out of the global handler) gets a
  // friendly message instead of a raw wire token.
  unauthorized: t("apiError.unauthorized"),
  // Cic M3 reviewer fix: bucket-G-unified 422 envelope. The
  // server attaches per-field error arrays via the top-level
  // `field_errors` key (mirrored into `err.info.field_errors`
  // by `readError`). When present, render a compact "field:
  // msg" summary so the user sees WHICH field is wrong and
  // WHY without parsing wire tokens; falls back to a generic
  // copy when the shape is degraded.
  validation_failed: (err) => {
    const fields = fieldErrorSummary(err);
    return fields !== null
      ? t("apiError.validationFailed", { fields })
      : t("apiError.validationFailedThe");
  },
  // Cic M3 reviewer fix: 422 admin-self-action guard. Reached
  // when an admin tries to disconnect or terminate their own
  // live session via `/admin/sessions`. AdminSessionsTab
  // surfaces the verb separately via its raw-token error
  // banner (operator console policy — operators want the
  // wire token for debugging); this arm exists so any other
  // surface that bubbles the ApiError up gets friendly copy.
  cannot_disconnect_self: t("apiError.cannotDisconnectSelf"),
  // #75 themes — the server caps theme creation/publish per day per
  // user (anti-abuse, ~5/day). Reached on Save/publish once the daily
  // budget is spent; the recourse is to wait.
  rate_limited: t("apiError.rateLimited"),
  // #75 themes — background-image upload pipeline errors (POST
  // /themes/background). The server validates content-type (raster
  // only, no SVG), a size cap, re-encodes to strip polyglots, and
  // SSRF-guards the fetch-by-URL path.
  not_raster: t("apiError.notRaster"),
  too_large: t("apiError.tooLarge"),
  ssrf_blocked: t("apiError.ssrfBlocked"),
  fetch_failed: t("apiError.fetchFailed"),
  image_reencode_failed: t("apiError.imageReencodeFailed"),
  // S6 (review 2026-07-19) — mode-1 login failure window tripped
  // for this source IP. Time-bounded (15 min), unlike the
  // themes-specific rate_limited "try tomorrow" copy.
  too_many_attempts: t("apiError.tooManyAttempts"),
  // #247 (review 2026-07-19 R1) — the /notify watch list hit its
  // per-network cap (`Grappa.Notify.max_entries/0`). A bounded
  // resource, not a rate — the recourse is pruning, not waiting.
  list_full: t("apiError.listFull"),
  // issue 2430 — 422 from `POST /networks/:id/e2e/messages`: an order's
  // answer (`expires_at`) that could no longer reach the bot in time. The
  // order goes unconfirmed; resending cannot help, giving it again can.
  too_late: t("apiError.tooLate"),
  // #162 — `/ignore` mask rejected by `Grappa.IRC.Mask.normalize/2`
  // (empty, whitespace, or not `nick!user@host`). A bare nick is
  // fine — it becomes `nick!*@*` server-side — so name the shape.
  invalid_mask: t("apiError.invalidMask"),
  // issue 2294 — the OPTIONAL second half of an `/ignore` entry, refused
  // by `Grappa.IRC.Ignore.normalize/3` (blank, CR/LF, or longer than any
  // message could be). Named apart from `invalid_mask` because the
  // operator typed two things and only one of them is the problem.
  invalid_text_pattern: t("apiError.invalidPattern"),
  // #364 bucket H (cross-surface S3) — four FallbackController tokens
  // whose server comments assert cic copy exists, but KnownApiErrorCode
  // had no arm, so they leaked the raw `<status> <code>` string into
  // operator-visible alerts.
  // REV-J M14 — 504 from any REST IRC-verb path (POST /messages, join,
  // part) when the Session.Server mailbox is blocked on a slow upstream
  // numeric. Retry-After: 10s; the recourse is a short retry.
  session_timeout: t("apiError.sessionTimeout"),
  // 422 from `ReadCursor.set/4` — the message_id exists but doesn't
  // belong to this (subject, network, channel). Request shape was
  // valid; the referenced row is out of scope for the read cursor.
  invalid_message: t("apiError.invalid"),
  // issue 2201 — 422 from `ReadCursor.set/4`: a DM read cursor for a
  // query window the subject no longer holds (closed, or never opened).
  // The write that used to re-create the cursor the close deleted.
  // Copy not vetted by vjt.
  no_query_window: t("apiError.noQueryWindow"),
  // #211 phase 4c — 409 from `POST /session/networks` accreting a
  // network the identity already holds a credential for. Not an error
  // the user must fix; the network is already there.
  already_attached: t("apiError.alreadyAttached"),
  // #299 item 8 — 429 when a visitor hits the 50-total owned-theme cap.
  // The server comment promises "a cap-specific 'delete a theme to make
  // room' hint (vs 'try tomorrow')" — distinct from `rate_limited`.
  theme_cap_reached: t("apiError.themeCapReached"),

  // ── #411 D6b — the 23 previously-unmapped REST tokens (product copy,
  //    vetted by vjt). Grouped by surface, same actionable-copy contract.

  // Upload pipeline. `file_too_large` carries `max_bytes` on the wire;
  // render it in human units (`formatBytes`) so the copy names the real cap,
  // with a graceful fallback to the capless (vetted) copy when the field is
  // absent or garbage — mirrors `credentials_present` / `anon_collision`.
  // The guard is finite-and-positive (not a bare `typeof`): a NaN/0 cap is
  // not a real limit, so it falls back rather than render "0 bytes".
  //
  // This is the GENERAL typed-error surface (a #411 drift-guard arm). Live
  // file uploads render their own 413 via `uploadOrchestrator`'s
  // `httpUploadMessage`, which now spells the cap via this SAME `formatBytes`
  // (#411 follow-up), so the two surfaces agree at every magnitude — an
  // admin-set 512 KB cap reads "512 KB" on both, not "0.5 MB" on one. The
  // orchestrator's `mbLabel` survives only for the fixed-unit "X of Y"
  // upload-progress line.
  file_too_large: ({ info }) => {
    const max = info.max_bytes;
    return typeof max === "number" && Number.isFinite(max) && max > 0
      ? t("apiError.fileTooLarge", { size: formatBytes(max) })
      : t("apiError.fileTooLargeThat");
  },
  // #39 — EXIF/QuickTime metadata strip failed; the upload is rejected
  // fail-CLOSED (storing the original would leak GPS + device identity).
  metadata_strip_failed: t("apiError.metadataStripFailed"),
  // UX-6-B1 — 507, the embedded uploader's global disk cap is full.
  // Operator-action affordance, like `network_busy`.
  insufficient_storage: t("apiError.insufficientStorage"),
  // UX-6-B1 — 415 MIME gate on `POST /api/uploads`. Distinct from
  // `not_raster` (the theme-background raster gate).
  unsupported_media_type: t("apiError.unsupportedMediaType"),
  // UX-6-B1 — 422 admin `PUT /admin/settings` with an out-of-shape
  // value. Carries the offending `field` (AdminSettingsTab highlights it).
  invalid_setting: t("apiError.invalidSetting"),
  // #609 — `PUT /admin/settings` tried to switch to addressing mode 2
  // (static mapping) but the capability probe (SourceAliasManager.arm/1)
  // refused to arm the prefix on THIS host, so the mode was NOT stored
  // (422, no state change — fallback_controller.ex). The wire `reason`
  // (captured into err.info by readError) names WHY. `no_static_prefix`
  // is the one operator-actionable case — mode 2 chosen with no prefix
  // set; every other reason is a substrate-capability refusal
  // (substrate_disabled, ip_nonlocal_bind_disabled, anyip_route_missing,
  // alias_not_permitted, wrapper_unavailable, …) so we surface it
  // verbatim rather than maintain a brittle per-atom copy table — the
  // operator wants the concrete probe reason to diagnose the host, not a
  // generic toast.
  addressing_unusable: ({ info: { reason } }) => {
    if (reason === "no_static_prefix") return t("apiError.addressingUnusable");
    return typeof reason === "string" && reason.length > 0
      ? t("apiError.addressingUnusableMode", { reason })
      : t("apiError.addressingUnusableMode2");
  },
  // #228 — a vhost selection outside the subject's allowed set (403).
  forbidden_vhost: t("apiError.forbiddenVhost"),
  // #266 — admin set a per-network `source_address` the host can't
  // bind/egress from (422). Distinct from `validation_failed` (bad IP shape).
  source_not_local: t("apiError.sourceNotLocal"),
  // Admin bucket 1 — 409 duplicate slug (`POST /admin/networks`) or
  // duplicate (host, port) (`POST /admin/networks/:id/servers`).
  already_exists: t("apiError.alreadyExists"),
  // Admin bucket 2 — 422, demote/delete refused for the sole admin
  // (would lock the deployment out of its own admin panel).
  last_admin: t("apiError.lastAdmin"),
  // Admin bucket 1 — 409, `DELETE /admin/networks/:id` with bound
  // credentials. `credential_count` is threaded through the wire so the
  // operator sees how many users to unbind first.
  credentials_present: ({ info }) =>
    typeof info.credential_count === "number"
      ? t("apiError.credentialsPresent", { n: `${info.credential_count}` })
      : t("apiError.credentialsPresentThis"),
  // L-web-1 / #40 — login nick failed `Identifier.portable_nick?/1` shape.
  // Charset from `@nick_regex`: letters, digits, `- _ [ ] { } | \ \` ^`,
  // ≤ 30 chars, not starting with a digit.
  malformed_nick: t("apiError.malformedNick", { signs: "- _ [ ] { } | \\ ` ^" }),
  // 401 — the login/network requires a password and none was supplied.
  password_required: t("apiError.passwordRequired"),
  // 401 — the supplied password was wrong (distinct from
  // `invalid_credentials`, the name-or-password oracle).
  password_mismatch: t("apiError.passwordMismatch"),
  // #211 phase 3 — 403, the network exists but is not in the visitor
  // allowlist (admin has not opted it in).
  network_not_visitor_enabled: t("apiError.networkNotVisitorEnabled"),
  // #211 phase 3 — 400, more than one visitor network is enabled but
  // the login named none. The picker must choose one.
  network_ambiguous: t("apiError.networkAmbiguous"),
  // #211 phase 3 — 503, no network is configured/enabled for guests.
  // #472 — this is a PERMANENT configuration state (an operator must opt a
  // network in), not a transient outage; the copy says so plainly. The old
  // "right now" wording read as a temporary blip that would clear itself.
  network_unconfigured: t("apiError.networkUnconfigured"),
  // U-0 — 500, the credential has no servers bound (operator misconfig);
  // `SessionPlan.resolve/1` can't build a plan.
  session_plan_resolve_failed: t("apiError.sessionPlanResolveFailed"),
  // 409 — a visitor's chosen name is taken at login time. Carries
  // `retry_after`; interpolate it like `network_unreachable`, with a
  // graceful fallback when absent.
  anon_collision: ({ info }) =>
    typeof info.retry_after === "number"
      ? t("apiError.anonCollision", { n: `${info.retry_after}` })
      : t("apiError.anonCollisionThat"),
  // 410 Gone — the visitor share link's TTL elapsed.
  share_token_expired: t("apiError.shareTokenExpired"),
  // 410 Gone — the visitor share link was already redeemed (one-shot).
  share_token_consumed: t("apiError.shareTokenConsumed"),
  // issue 2430 — 409: `E2eKeys` caps a subject at three devices per
  // network (issue 2576) and this would be a fourth.
  too_many_devices: t("apiError.tooManyDevices"),
  // 409 — a device list signed by another master than the one grappa
  // holds: another device put its list first. No advice to reset: a
  // replace repeated now would destroy that device's fresh identity.
  master_mismatch: t("apiError.masterMismatch"),
  // 409 — the list's version does not rise above the stored one: another
  // device changed the list first. Re-read it and sign a higher version.
  stale_list: t("apiError.staleList"),
  // 409 — the current list still names this device.
  listed_device: t("apiError.listedDevice"),
  // 422 — a well-signed list naming a key no device of the account
  // registered on this network.
  unknown_device: t("apiError.unknownDevice"),
  // issue 2430 S1 — 409: a device claiming its own key, or copying a
  // message to itself, on the sibling doors.
  same_device: t("apiError.sameDevice"),
  // 409 — the sibling holds no key at all, so it cannot be reached until
  // it uploads new ones (it does on connect).
  keyless_device: t("apiError.keylessDevice"),
  // 409 — the sibling's key was taken between grappa's pick and the
  // hand-out. Asking again gets the next one.
  key_taken: t("apiError.taken"),
  // 409 — the sibling was dropped from the account between the lookup
  // and the copy going into its inbox.
  removed_device: t("apiError.removedDevice"),
  // 413 — the sibling's encrypted inbox (or its share of this account's
  // own copies) is full; the copy is simply missing there.
  inbox_full: t("apiError.inboxFull"),
  // issue 2486 — 409: the encrypted-chat request is no longer in the
  // state the action needs (already answered, cancelled, or one this
  // account must answer rather than dismiss).
  request_state: t("apiError.request"),
  // issue 2486 — 422: too many encrypted chat requests are open on
  // this network. Ours never lapse (an expired one stays until it is
  // retried or dismissed), so only a dismissal frees a room.
  requests_full: t("apiError.requestsFull"),
  // issue 2430 X1 — 409: another device already joined this pairing. A
  // pairing adds one device; the other screen can start a new one.
  pairing_already_joined: t("apiError.pairingAlreadyJoined"),
  // 409 — this device opened the rendezvous it is trying to join.
  pairing_own_rendezvous: t("apiError.pairingOwnRendezvous"),
  // 409 — the opening side posted before anyone joined; the joiner
  // speaks first.
  pairing_not_joined: t("apiError.pairingNotJoined"),
  // 403 — a third device of the account: it is neither side.
  pairing_not_a_party: t("apiError.pairingNotAParty"),
  // 413 — the rendezvous's message budget is spent.
  pairing_full: t("apiError.pairingFull"),
  // 410 Gone — #124 retired the perform page's nickserv password input.
  // Only a stale service-worker-cached bundle can still send the key, so
  // the copy names the reload AND where the field went: an operator seeing
  // this is mid-way through repairing a password and must not be left
  // hunting for it.
  nickserv_pass_retired: t("apiError.nickservPassRetired"),
  // #976 — 404 from DELETE /networks/:slug/invites/:channel: the window
  // holds no invite. Almost always benign and self-correcting (it was
  // joined, or declined on another device, and the banner is on its way
  // out from that state change), so the copy states the outcome the
  // operator wanted rather than raising an alarm about a race.
  not_invited: t("apiError.notInvited"),
  // Shared token, REST side — CRLF/NUL in an IRC-bound field (400).
  // Mirrors the channel-side copy for the same token.
  invalid_line: t("apiError.invalidLine"),
  // Shared token, REST side — text payload over the byte cap (413).
  // The wire carries `limit`; plain copy (no formatter needed).
  body_too_large: t("apiError.tooLargeThat"),
  // #41 — 409 from POST /admin/reload, which is loopback-gated: the
  // browser can never reach it, so no user will ever see this string.
  // The arm exists because the union is generated from every REST
  // token the server can emit and the switch is exhaustive by
  // construction. Copy stays operator-shaped, not reassuring.
  contract_migrations_pending: t("apiError.contractMigrationsPending"),
  // #1348 — 409 from the same loopback-gated POST /admin/reload, so
  // this string is likewise unreachable from a browser and exists
  // because the union is exhaustive. Deliberately NOT the sibling's
  // copy: a restart is what the other token asks for and the wrong
  // move for this one, which needs the duplicate resolved in the repo.
  duplicate_migration_versions: t("apiError.duplicateMigrationVersions"),
  // #1850 — 409 from the same loopback-gated POST /admin/reload, so
  // likewise unreachable from a browser; the arm exists because the
  // union is exhaustive. Copy matches the contract-migration arm's
  // ASK (a full restart) without borrowing its REASON: nothing is
  // wrong with the database here, the new code simply is not on the
  // path the running node reads.
  stale_code_path: t("apiError.staleCodePath"),
  // issue 1112 — 409 from the same loopback-gated POST /admin/reload, so
  // likewise unreachable from a browser; the arm exists because the
  // union is exhaustive. The ASK is the code-path arm's (a full restart),
  // the REASON its own: the code is on the path, but the release was
  // built on an Erlang or Elixir the running node does not run.
  stale_toolchain: t("apiError.staleToolchain"),
  // #1196 — 403 for a per-client token on a credential-management
  // route. cic authenticates with a browser session, so this arm is
  // unreachable from here in practice; it exists because the union is
  // generated from every REST token the server can emit. Copy is
  // written for whoever does see it: a client author reading a
  // grappa error body, who needs "use the browser", not "log in
  // again".
  client_token_scope: t("apiError.clientTokenScope"),
  // #1196 — 422, the account is holding its maximum number of live
  // client tokens. A bounded list, so the remedy is to make room
  // rather than to wait.
  client_token_cap_reached: t("apiError.clientTokenCapReached"),
  // #2089 — 404 from the DCC consent doors: the offer id names nothing
  // in the session's held set. Benign and self-correcting in every
  // reachable case (it expired, or it was accepted/refused on another
  // device and `dcc_offer_resolved` is already taking this banner
  // down), so the copy states the outcome rather than raising an
  // alarm — the same posture, and deliberately the same shape, as its
  // twin `not_invited` above. It names no file: the handle is all the
  // caller had, and inventing a name here would diverge from
  // `Dcc.Report.display_filename/1`, the one speller of that string.
  not_held: t("apiError.notHeld"),
} satisfies Record<ErrorJSONRestErrorToken, Copy>;
