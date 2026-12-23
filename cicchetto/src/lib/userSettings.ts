// User settings client — push-notifications cluster B3 (2026-05-14).
//
// Mirrors the wire shape of `GrappaWeb.UserSettingsJSON` and
// `Grappa.UserSettings.notification_prefs/0`. The server is the
// authoritative source — cic posts the full prefs map on every
// change (no PATCH/diff semantics) and re-reads on settings-drawer
// open. Read-from-cache is avoided so multi-device prefs converge
// after a single round-trip.
//
// Validation lives on the server (at-least-one-trigger + non-empty-
// string list members + lowercase normalization). cic submits the
// raw checkbox + textarea values; the 422 envelope (per
// FallbackController) carries `field_errors.notification_prefs`
// when the master toggle would silently mute the user — render
// inline.

import { ApiError, readError } from "./api";
import { type BanMaskForm, isBanMaskForm } from "./banMask";
import type { ByKey } from "./byKey";
import type { DateFormatKey } from "./dateFormat";
import { DEFAULT_NOTIFICATION_SOUND, type NotificationSound } from "./notificationSound";
import type { PresencePref } from "./presenceFilter";
import type { TimeFormatKey } from "./timeFormat";

// #866 — one muted conversation. `until` is a unix timestamp in SECONDS
// (the `upload_ttl_seconds` unit, not JS milliseconds); `null` means the
// mute is permanent. The field exists from day one even though this cut
// exposes no snooze picker, so a later "mute for 8 hours" needs no second
// structure beside this one — vjt's Q1 ruling.
export type MutedTarget = {
  until: number | null;
};

// Keyed by the FOLDED conversation: `canonicalChannel(channel)` for a
// channel, `canonicalChannel(peer)` for a DM. NOT by the row's `channel`
// field — an inbound DM carries `channel = own_nick`, so that key would
// make "mute me" mean "mute every DM I ever receive".
export type MutedTargets = Record<string, MutedTarget>;

export type NotificationPrefs = {
  channel_messages_all: boolean;
  channel_messages_only: string[];
  channel_mentions: boolean;
  private_messages_all: boolean;
  private_messages_only: string[];
  // #378 — the two `/notify` presence gates. They gate PUSH only: the in-app
  // presence toast fires regardless, on `initial: false` alone. Required (not
  // optional like `muted_targets`) because the server's `cast_bools` requires
  // every boolean present in a PUT — the full-PUT save path below has to
  // carry them or the save 422s.
  presence_online: boolean;
  presence_offline: boolean;
  // Optional because cic ships independently of the server (#618): a bundle
  // newer than the BEAM it talks to must tolerate the field being absent
  // rather than crash the predicate on every arriving message. Present in
  // DEFAULT_NOTIFICATION_PREFS, and every reader defaults it to `{}`.
  muted_targets?: MutedTargets;
  // #1480 — the in-app beep preset. Optional for the same reason as
  // `muted_targets` and it runs BOTH ways here: this bundle may be talking to
  // a BEAM that predates the key, and the server treats an absent key on the
  // PUT as "unchanged" rather than "reset to default", so neither side reads
  // the other's silence as a choice.
  notification_sound?: NotificationSound;
};

export type NotificationPrefsResponse = {
  notification_prefs: NotificationPrefs;
};

export const DEFAULT_NOTIFICATION_PREFS: NotificationPrefs = {
  channel_messages_all: false,
  channel_messages_only: [],
  channel_mentions: true,
  private_messages_all: true,
  private_messages_only: [],
  presence_online: false,
  presence_offline: false,
  muted_targets: {},
  notification_sound: DEFAULT_NOTIFICATION_SOUND,
};

export async function getNotificationPrefs(token: string): Promise<NotificationPrefs> {
  const res = await fetch("/me/settings/notification-prefs", {
    headers: { authorization: `Bearer ${token}` },
  });
  if (!res.ok) {
    throw new ApiError(res.status, res.statusText || "notification_prefs_get_failed");
  }
  const body = (await res.json()) as NotificationPrefsResponse;
  return body.notification_prefs;
}

export async function putNotificationPrefs(
  token: string,
  prefs: NotificationPrefs,
): Promise<NotificationPrefs> {
  const res = await fetch("/me/settings/notification-prefs", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify(prefs),
  });
  // #112 — route through the ONE error decoder: dedups the redundant `error`
  // key from `info` AND fires the shared 401 dead-token handler this inline
  // shaper skipped (see `readError` moduledoc).
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as NotificationPrefsResponse;
  return body.notification_prefs;
}

// ---------------------------------------------------------------------------
// auto_away_debounce_seconds — #348.
//
// How long the bouncer waits, after the subject's last device goes
// hidden, before telling the network they are away. ONE scalar carries
// three states, because the delay and the off switch are one control:
//
//   null  no preference — the server's own default applies. cic does NOT
//         know that number and must not print one: it is a server
//         constant, and a copy here would drift the day it changes.
//   0     off. The bouncer arms no timer at all.
//   N     seconds.
//
// The accepted range lives on the server, deliberately un-mirrored here
// for the same reason: an out-of-range value comes back as a 422 whose
// message names the bounds, which is one source of truth instead of two.
// ---------------------------------------------------------------------------

export type AutoAwayDebounceResponse = {
  auto_away_debounce_seconds: number | null;
};

export async function getAutoAwayDebounceSeconds(token: string): Promise<number | null> {
  const res = await fetch("/me/settings/auto-away-debounce-seconds", {
    headers: { authorization: `Bearer ${token}` },
  });
  if (!res.ok) {
    throw new ApiError(res.status, res.statusText || "auto_away_debounce_get_failed");
  }
  const body = (await res.json()) as AutoAwayDebounceResponse;
  return body.auto_away_debounce_seconds;
}

export async function putAutoAwayDebounceSeconds(
  token: string,
  seconds: number | null,
): Promise<number | null> {
  const res = await fetch("/me/settings/auto-away-debounce-seconds", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ auto_away_debounce_seconds: seconds }),
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as AutoAwayDebounceResponse;
  return body.auto_away_debounce_seconds;
}

// ---------------------------------------------------------------------------
// upload_ttl_seconds — UX-4 bucket M (2026-05-19).
//
// Server stores the operator's upload-TTL preference as an integer of
// seconds, in the `user_settings.data` JSON column under key
// `"upload_ttl_seconds"`. `null` is the "no preference set — fall back
// to the active host's `defaultTtl`" sentinel.
//
// Cic translates between the integer seconds and the host-specific
// token spelling (`"24h"` for litterbox's wire format) at the
// SettingsDrawer + uploadOrchestrator boundaries. The server stays
// oblivious to per-host ladders.
// ---------------------------------------------------------------------------

export type UploadTtlResponse = {
  upload_ttl_seconds: number | null;
};

export async function getUploadTtlSeconds(token: string): Promise<number | null> {
  const res = await fetch("/me/settings/upload-ttl-seconds", {
    headers: { authorization: `Bearer ${token}` },
  });
  if (!res.ok) {
    throw new ApiError(res.status, res.statusText || "upload_ttl_get_failed");
  }
  const body = (await res.json()) as UploadTtlResponse;
  return body.upload_ttl_seconds;
}

export async function putUploadTtlSeconds(
  token: string,
  seconds: number | null,
): Promise<number | null> {
  const res = await fetch("/me/settings/upload-ttl-seconds", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ upload_ttl_seconds: seconds }),
  });
  // #112 — route through the ONE error decoder (see the notification-prefs
  // twin above): dedups `info.error` + fires the shared 401 handler.
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as UploadTtlResponse;
  return body.upload_ttl_seconds;
}

// ---------------------------------------------------------------------------
// vhost (source-bind) selection — #228.
//
// The server owns the set of vhosts a subject is allowed to bind to and
// the subject's current selection. `available` is the allow-set (each
// carries `in_pool` so the widget can group pool vs. non-pool, plus
// `granted` = an explicit per-subject grant row, for the V2 3-section
// bucketing — #251); `selection` is the subject's chosen addresses. There
// is no admin pin anymore (#251) — the user always self-selects.
//
// cic submits the raw selected addresses on every change (no diff
// semantics, mirroring the notification-prefs full-PUT convention). The
// 4xx envelope carries `error: "forbidden_vhost"` (a selected address
// isn't allowed) or `error: "bad_request"` (selection wasn't a list) —
// same body-parse-for-error-code dance as `putUploadTtlSeconds`.
// ---------------------------------------------------------------------------

export type VhostOption = {
  address: string;
  in_pool: boolean;
  granted: boolean;
  // #252 — the address's reverse-DNS (cloak) name, resolved server-side
  // (the DNS is the source of truth; nothing persisted). The vhost
  // sub-page renders this as the primary label with `address` as a muted
  // subline. Always a string: falls back to the raw `address` when the
  // address has no PTR record or the name isn't cached yet.
  name: string;
};

export type VhostSettingsView = {
  available: VhostOption[];
  selection: string[];
};

export async function getVhostSettings(token: string): Promise<VhostSettingsView> {
  const res = await fetch("/me/settings/vhost", {
    headers: { authorization: `Bearer ${token}` },
  });
  if (!res.ok) {
    throw new ApiError(res.status, res.statusText || "vhost_get_failed");
  }
  return (await res.json()) as VhostSettingsView;
}

export async function putVhostSelection(
  token: string,
  selection: string[],
): Promise<VhostSettingsView> {
  const res = await fetch("/me/settings/vhost", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ selection }),
  });
  // #112 — route through the ONE error decoder (see the notification-prefs
  // twin above): dedups `info.error` + fires the shared 401 handler.
  if (!res.ok) throw await readError(res);
  return (await res.json()) as VhostSettingsView;
}

// ---------------------------------------------------------------------------
// aliases — user-defined command aliases (#385).
//
// A `%{name => expansion}` string map. Expansion grammar ($1..$9 / $N- / $* /
// implicit append), builtin-collision precedence, and recursion depth are
// all client-side (slashCommands.ts owns the DISPATCH table). The server
// validates only structural shape and returns the NORMALIZED map (names
// lowercased + trimmed), which the store mirrors as authoritative.
//
// Full-map PUT, no PATCH/diff — mirrors the notification-prefs convention.
// The body is wrapped under an `aliases` key so an empty map ("clear all")
// is distinguishable from a malformed request. The 422 envelope carries
// `field_errors.aliases`; the whole body is stashed on ApiError.info so
// friendlyApiError can render the per-field summary inline.
// ---------------------------------------------------------------------------

// Keyed by a name the user chose, so a `ByKey` (issue 2453). The parsed JSON
// already holds every name as an own property.
export type Aliases = ByKey<string>;

export type AliasesResponse = {
  aliases: Aliases;
};

export async function getAliases(token: string): Promise<Aliases> {
  const res = await fetch("/me/settings/aliases", {
    headers: { authorization: `Bearer ${token}` },
  });
  if (!res.ok) {
    throw new ApiError(res.status, res.statusText || "aliases_get_failed");
  }
  const body = (await res.json()) as AliasesResponse;
  return body.aliases;
}

export async function putAliases(token: string, aliases: Aliases): Promise<Aliases> {
  const res = await fetch("/me/settings/aliases", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ aliases }),
  });
  // #112 — route through the ONE error decoder (see the notification-prefs
  // twin above): dedups `info.error` + fires the shared 401 handler.
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as AliasesResponse;
  return body.aliases;
}

// ---------------------------------------------------------------------------
// command counts — how many times the subject sent each command (issue 2584).
//
// A `%{verb => count}` map the `/` menu orders by, most used first. The CLIENT
// writes it, one verb per command that goes out: the server never sees the
// verb as typed (an alias arrives expanded, a local command not at all), so it
// cannot count by itself. Both doors answer the whole map. There is no event;
// the store re-reads at every user-topic (re)join. Contract and the
// protocol-61 gate: CLIENT_PROTOCOL.md §8f, commandUsage.ts.
// ---------------------------------------------------------------------------

// Keyed by a verb the user typed (an alias name among them), so a `ByKey`.
export type CommandCounts = ByKey<number>;

type CommandCountsResponse = { command_counts: CommandCounts };

export async function getCommandCounts(token: string): Promise<CommandCounts> {
  const res = await fetch("/me/settings/command-counts", {
    headers: { authorization: `Bearer ${token}` },
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as CommandCountsResponse;
  return body.command_counts;
}

// The verb and NOTHING after it: `/ns identify <password>` posts `ns`.
export async function postCommandCount(token: string, verb: string): Promise<CommandCounts> {
  const res = await fetch("/me/settings/command-counts", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ verb }),
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as CommandCountsResponse;
  return body.command_counts;
}

// ---------------------------------------------------------------------------
// display_prefs — server-backed display preferences (#449).
//
// The presence filter (#222), timestamp format (#217), and colored nicklist
// (#443) were localStorage-only, so they never converged across one account's
// devices (a desktop toggle stayed invisible on the iOS PWA — reported by
// Hypnotize). Move them onto a server-authoritative full-map path, but synced
// like the THEME (`customTheme.ts`): boot-cached apply for a FOUC-free first
// paint, then a login reconcile. The coordinator that owns the apply / seed-up
// logic is `displayPrefs.ts`; this module is only the fetch pair.
//
// `persisted` is the seed-up discriminator (mirrors the server's
// `display_prefs_persisted?/1`): `get_display_prefs/1` always returns a
// complete shape from defaults, so `false` (never written) vs `true` (server
// carries prefs) is the ONLY way the client can tell whether to push its local
// values up or let the server win. Additive per #447 — a pre-#449 server omits
// the field, so it is optional and the coordinator treats absent as `false`
// (seed-up), which is the safe direction (never wipes another device's config).
//
// Tri-state (NON-NEGOTIABLE): `presence_filter` values are `"show" | "hide"`;
// UNSET is the ABSENCE of a channel key, never a third value. The wire carries
// exactly the pinned channels; the coordinator's `resolvePresenceVisible`
// derives the size default for unset channels client-side.
// ---------------------------------------------------------------------------

export type DisplayPrefs = {
  time_format: TimeFormatKey;
  colored_nicklist: boolean;
  presence_filter: Record<string, PresencePref>;
  // #1766 — OPTIONAL on the READ side, always sent on the write side. A server
  // predating #1766 omits it, and this bundle can be deployed ahead of the
  // server (`deploy-m42.sh --cic` ships the bundle alone). Typed as required,
  // `applyServerPrefs` would hand `undefined` to the local setter and the bar
  // would vanish for every user until the server caught up — the mirror of the
  // skew the server tolerates on the PUT. Absent ⇒ the default, exactly like
  // `persisted?` below. `buildWireMap()` always populates it.
  show_bottom_bar?: boolean;
  // #2029 — OPTIONAL for exactly the reason above, and now the reason is a
  // pattern rather than one key's quirk: every key added after the shape first
  // shipped is absent-tolerant in BOTH directions, so a bundle and a server
  // that disagree about the shape degrade instead of breaking. Absent ⇒ the
  // default (strip OFF, colours render). `buildWireMap()` always populates it.
  strip_formatting?: boolean;
  // #2037 B — the events pill opt-in. Optional for the same reason as the two
  // above: an older server omits it on the way in.
  show_event_badge?: boolean;
  // issue 2167 — bold on own-nick mention rows. Optional for the same reason
  // as the three above, and the DEFAULT is the difference worth knowing:
  // `true`, so an older server's omission leaves the bold ON rather than
  // silently removing it. `buildWireMap()` always populates it.
  bold_mentions?: boolean;
  // issue 2270 — the date NOTATION key. Optional for the same `--cic` skew
  // reason as the four above, and the FIRST of the absent-tolerant keys that
  // is not a boolean: absent ⇒ `"auto"`, the key that defers to the resolved
  // locale. `buildWireMap()` always populates it.
  date_format?: DateFormatKey;
  // Issue 362 — the language of the texts: "auto" or a code. An older server
  // omits it on the way in, and then this browser keeps what it has. On the way
  // out it is there only while the server has not confirmed a choice made here.
  language?: string;
};

export type DisplayPrefsResponse = {
  display_prefs: DisplayPrefs;
  // Optional: a pre-#449 server omits it. Absent ⇒ treat as not-persisted.
  persisted?: boolean;
};

export async function getDisplayPrefs(token: string): Promise<DisplayPrefsResponse> {
  const res = await fetch("/me/settings/display-prefs", {
    headers: { authorization: `Bearer ${token}` },
  });
  // #449 — ISOLATED from the dead-token handler (`fireDeadTokenHandler: false`):
  // this is a boot-APPLIED cosmetic fetch (`mountDisplayPrefsSync` fires it on
  // every token presence), so a transient 401 must NOT log out a valid session.
  // It still throws so the coordinator keeps its FOUC-free boot cache.
  if (!res.ok) throw await readError(res, false);
  return (await res.json()) as DisplayPrefsResponse;
}

export async function putDisplayPrefs(
  token: string,
  prefs: DisplayPrefs,
): Promise<DisplayPrefsResponse> {
  const res = await fetch("/me/settings/display-prefs", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ display_prefs: prefs }),
  });
  // #112 — route through the ONE error decoder (dedups `info.error`, carries
  // `field_errors.display_prefs` on a 422 DOS-bound rejection). #449 — but
  // ISOLATED from the dead-token handler (`fireDeadTokenHandler: false`): the
  // synced PUT fires at boot (seed-up) and on every cosmetic toggle, so a
  // transient 401 must NOT clear a valid session's token. Fire-and-forget
  // callers already swallow the throw and keep the optimistic local state.
  if (!res.ok) throw await readError(res, false);
  return (await res.json()) as DisplayPrefsResponse;
}

// ---------------------------------------------------------------------------
// show_peer_profiles — M2. Opt-in to grappa querying OTHER users' CTCP
// USERINFO profile (the member-list gender badge's source). Default
// `false`. No live-broadcast bridge — a live session picks the change up
// on its next (re)spawn, so there's no cross-device sync signal to mirror
// here beyond a normal re-fetch on drawer open.
// ---------------------------------------------------------------------------

export type ShowPeerProfilesResponse = {
  show_peer_profiles: boolean;
};

export async function getShowPeerProfiles(token: string): Promise<boolean> {
  const res = await fetch("/me/settings/show-peer-profiles", {
    headers: { authorization: `Bearer ${token}` },
  });
  // #449, same reasoning as `getDisplayPrefs` above — ISOLATED from the
  // dead-token handler (`fireDeadTokenHandler: false`). This fires at
  // boot, not on a user action, and it is a COSMETIC read: a transient
  // 401 here must not clear a valid session's token and bounce the whole
  // Shell back to the login screen. `loadShowPeerProfiles` already
  // swallows the throw and leaves the cache at the server's own default.
  if (!res.ok) throw await readError(res, false);
  const body = (await res.json()) as ShowPeerProfilesResponse;
  return body.show_peer_profiles;
}

export async function putShowPeerProfiles(token: string, enabled: boolean): Promise<boolean> {
  const res = await fetch("/me/settings/show-peer-profiles", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ show_peer_profiles: enabled }),
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as ShowPeerProfilesResponse;
  return body.show_peer_profiles;
}

// ---------------------------------------------------------------------------
// upload_confirm_enabled — #1883. Opt-IN to being asked before an upload
// leaves the device, for every door `uploadOrchestrator.triggerUploads`
// serves (picker, drop, pasted file, paste-as-.txt, OS share).
//
// Default `false`, so an operator who never opens settings is never asked.
// That default is the reversal #1883's own note argued against; the whole
// argument, and what changed, is on the server accessor
// (`Grappa.UserSettings.get_upload_confirm_enabled/1`) — the one place a
// reader of either side will find it.
//
// Read at UPLOAD time, not at boot: the confirm is a cic dialog and the
// server only stores the flag, so a flip takes effect on the next upload
// with no session involvement (unlike show_peer_profiles above, which the
// bouncer acts on and therefore waits for a respawn).
// ---------------------------------------------------------------------------

export type UploadConfirmEnabledResponse = {
  upload_confirm_enabled: boolean;
};

export async function getUploadConfirmEnabled(token: string): Promise<boolean> {
  const res = await fetch("/me/settings/upload-confirm-enabled", {
    headers: { authorization: `Bearer ${token}` },
  });
  // ISOLATED from the dead-token handler, exactly as `getShowPeerProfiles`
  // above: this is a cosmetic boot read, and a transient 401 must not clear
  // a valid session's token and bounce the Shell to the login screen.
  if (!res.ok) throw await readError(res, false);
  const body = (await res.json()) as UploadConfirmEnabledResponse;
  return body.upload_confirm_enabled;
}

export async function putUploadConfirmEnabled(token: string, enabled: boolean): Promise<boolean> {
  const res = await fetch("/me/settings/upload-confirm-enabled", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ upload_confirm_enabled: enabled }),
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as UploadConfirmEnabledResponse;
  return body.upload_confirm_enabled;
}

// ---------------------------------------------------------------------------
// ban_mask_form — issue 2347. The ban type `/kb` and the Kickban menu entry
// send: "nick" (`nick!*@*`), "host" (`*!*@host`, the default and what `/kb`
// always sent) or "user_host" (`*!user@host`). The explicit Ban nick / Ban
// host rows keep their own form and never read this.
//
// A value off the closed set — a future server's new form — reads as "host":
// a form this bundle cannot build must not become some other ban.
// ---------------------------------------------------------------------------

export type BanMaskFormResponse = {
  ban_mask_form: string;
};

export async function getBanMaskForm(token: string): Promise<BanMaskForm> {
  const res = await fetch("/me/settings/ban-mask-form", {
    headers: { authorization: `Bearer ${token}` },
  });
  // ISOLATED from the dead-token handler, like `getUploadConfirmEnabled`
  // above: a boot read, and a transient 401 must not log the session out.
  if (!res.ok) throw await readError(res, false);
  const body = (await res.json()) as BanMaskFormResponse;
  return isBanMaskForm(body.ban_mask_form) ? body.ban_mask_form : "host";
}

export async function putBanMaskForm(token: string, form: BanMaskForm): Promise<BanMaskForm> {
  const res = await fetch("/me/settings/ban-mask-form", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ ban_mask_form: form }),
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as BanMaskFormResponse;
  return isBanMaskForm(body.ban_mask_form) ? body.ban_mask_form : "host";
}

// ---------------------------------------------------------------------------
// The two leave reasons — issue 2150.
//
// `quit_part_reason` is the message sent when the subject leaves without
// typing one (`/quit`, `/part`, the sidebar ×). `auto_away_reason` is what
// the bouncer sends when IT marks them away after the debounce fires.
//
// Both carry `string | null` and share one rule that matters here: the
// EMPTY STRING CLEARS. The server normalises `""` to "no default" and
// deletes the key, so cic can post the field's raw contents — including an
// emptied input — without a special "clear" verb.
//
// Neither ceiling nor charset rule is mirrored on this side. An oversized
// or CRLF-bearing reason comes back as a 422 whose message names the
// problem, which is one source of truth instead of two — the same posture
// `auto_away_debounce_seconds` takes on its range.
//
// `null` from the auto-away GET means "the server keeps its own constant".
// cic does NOT know that string and must not print one: it is server-owned
// and a copy here would drift the day it changes.
// ---------------------------------------------------------------------------

export type QuitPartReasonResponse = {
  quit_part_reason: string | null;
};

export async function getQuitPartReason(token: string): Promise<string | null> {
  const res = await fetch("/me/settings/quit-part-reason", {
    headers: { authorization: `Bearer ${token}` },
  });
  // ISOLATED from the dead-token handler, like `getUploadConfirmEnabled`
  // above: a cosmetic boot read must not clear a valid session's token on a
  // transient 401 and bounce the Shell to the login screen.
  if (!res.ok) throw await readError(res, false);
  const body = (await res.json()) as QuitPartReasonResponse;
  return body.quit_part_reason;
}

export async function putQuitPartReason(
  token: string,
  reason: string | null,
): Promise<string | null> {
  const res = await fetch("/me/settings/quit-part-reason", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ quit_part_reason: reason }),
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as QuitPartReasonResponse;
  return body.quit_part_reason;
}

export type AutoAwayReasonResponse = {
  auto_away_reason: string | null;
};

export async function getAutoAwayReason(token: string): Promise<string | null> {
  const res = await fetch("/me/settings/auto-away-reason", {
    headers: { authorization: `Bearer ${token}` },
  });
  if (!res.ok) throw await readError(res, false);
  const body = (await res.json()) as AutoAwayReasonResponse;
  return body.auto_away_reason;
}

export async function putAutoAwayReason(
  token: string,
  reason: string | null,
): Promise<string | null> {
  const res = await fetch("/me/settings/auto-away-reason", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ auto_away_reason: reason }),
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as AutoAwayReasonResponse;
  return body.auto_away_reason;
}

// ---------------------------------------------------------------------------
// The auto-away nick suffix — #1894.
//
// `<nick>` becomes `<nick><suffix>` while the bouncer holds the subject
// auto-away, and goes back when they return. `null` means the rename is
// OFF, which is the default and what every subject had before the setting
// existed — unlike the two reasons above, `null` here hides no server-side
// string, because there is none: nothing happens at all.
//
// Same empty-string rule as the reasons: the server normalises `""` to
// `null` and deletes the key, so emptying the input IS the off switch.
//
// The nick charset is deliberately NOT mirrored on this side. An illegal
// suffix comes back as a 422 whose message names the rule, which is one
// source of truth instead of two — the posture the reasons take on their
// byte ceiling and the debounce takes on its range.
// ---------------------------------------------------------------------------

export type AwayNickSuffixResponse = {
  away_nick_suffix: string | null;
};

export async function getAwayNickSuffix(token: string): Promise<string | null> {
  const res = await fetch("/me/settings/away-nick-suffix", {
    headers: { authorization: `Bearer ${token}` },
  });
  if (!res.ok) throw await readError(res, false);
  const body = (await res.json()) as AwayNickSuffixResponse;
  return body.away_nick_suffix;
}

export async function putAwayNickSuffix(
  token: string,
  suffix: string | null,
): Promise<string | null> {
  const res = await fetch("/me/settings/away-nick-suffix", {
    method: "PUT",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ away_nick_suffix: suffix }),
  });
  if (!res.ok) throw await readError(res);
  const body = (await res.json()) as AwayNickSuffixResponse;
  return body.away_nick_suffix;
}
