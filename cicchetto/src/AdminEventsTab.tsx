import { type Component, For } from "solid-js";
import AdminBadge, { type Tone } from "./admin/AdminBadge";
import AdminCard from "./admin/AdminCard";
import { AdminEmpty } from "./admin/AdminStatus";
import { formatLogInstant } from "./admin/formatInstant";
import { adminEvents } from "./lib/adminEvents";
import type { WireAdminEvent } from "./lib/api";
import { assertNever } from "./lib/assertNever";
import { formatDurationExact } from "./lib/duration";
import { t } from "./lib/i18n";
import type {
  AdminEventsWireLoginThrottleDoor,
  AdminEventsWireLoginThrottleScope,
} from "./lib/wireTypes";

// M-11 — Admin events tab. Renders the in-memory ring buffer from
// `adminEvents()` newest-first. Per `feedback_no_localized_strings_server_side`,
// the server emits structured data only; this component owns ALL
// human-readable rendering.
//
// Per `feedback_no_silent_drops_closed`, `renderEvent`'s switch is
// exhaustive on `WireAdminEvent["kind"]`. Adding a new server-side
// arm without a case here trips `tsc` via `assertNever`.
//
// Per `feedback_e2e_user_class_parity_matrix`: admin-gated EXEMPT.
//
// Admin redesign (2026-08-07 plan, Layer 4) — onto the shared
// primitives. This tab and Session Log render the same thing, a
// timestamped log line, and used to do it through two disjoint sets of
// class names with no CSS behind either; they now share the `.adm-log*`
// shape (default.css). Shared as CSS rather than as a component on
// purpose: the SHAPE is common, the COLUMNS are not (Events has three
// cells, Session Log five), and a primitive parameterised over a column
// array would be heavier than the markup it replaced.
//
// This tab has NO refresh button and NO error row, and gains neither
// here: `adminEvents()` is a live in-memory ring fed by the channel
// subscription AdminPane owns, so there is nothing to re-fetch and no
// request that can fail. The toolbar carries the count line alone.

// Admin-event kind → badge tone. All 27 arms of `renderEvent` below are
// listed; `tsc` will not let this map fall behind them, because it is
// keyed on the same `WireAdminEvent["kind"]` union.
//
// The axis is the VERB, not severity. Severity does not survive 27
// values — half of these are neither good nor bad, they are just things
// that happened — but "what kind of change is this" does, and it is what
// an operator actually scans for: did something get made, altered,
// destroyed, refused, or swept up on a timer.
//
//   ok       something was created or restored
//   info     something existing was altered
//   danger   something was destroyed or forcibly ended
//   warn     something was refused or a guard tripped
//   neutral  automatic housekeeping, nobody asked for it
//
// `circuit_open` is a warn and `circuit_close` an ok because the breaker
// opening is the network being refused; `capacity_reject`,
// `login_throttled` and `web_session_severed` are the other guards.
// Reaper and upload sweeps are neutral: they are the timer doing its
// job, and colouring them would make routine noise look like news.
// `cap_counts_changed` is neutral for the same reason — it is a live
// projection tick, not an operator's decision.
const EVENT_TONE: Record<WireAdminEvent["kind"], Tone> = {
  // created / restored
  //
  // #982's share-token mint is an admin handing a locked-out visitor a
  // way back in — something granted, not something destroyed — so it
  // sits with the other constructive verbs. It is also worth SEEING: it
  // is the one event here that hands out access, so it should not read
  // as routine.
  visitor_share_token_minted: "ok",
  // #1306 — the user self-mint sits with it for the same reason: access
  // granted, not destroyed, and worth seeing rather than routine. Same
  // tone deliberately — the operator triages "a share link exists" as
  // one class, and a louder tone here would read as "this one is
  // suspicious", which it is not by itself.
  user_share_token_minted: "ok",
  user_created: "ok",
  network_created: "ok",
  server_added: "ok",
  credential_bound: "ok",
  circuit_close: "ok",
  circuit_reset: "ok",

  // altered
  user_updated: "info",
  user_password_changed: "info",
  network_caps_updated: "info",
  server_updated: "info",
  credential_updated: "info",

  // destroyed / forcibly ended
  user_deleted: "danger",
  network_deleted: "danger",
  server_removed: "danger",
  credential_unbound: "danger",
  visitor_deleted: "danger",
  session_terminated: "danger",
  session_disconnected: "danger",

  // refused / guard tripped
  circuit_open: "warn",
  capacity_reject: "warn",
  login_throttled: "warn",
  web_session_severed: "warn",

  // automatic housekeeping
  visitor_reaped: "neutral",
  reaper_swept: "neutral",
  upload_reaped: "neutral",
  uploads_swept: "neutral",
  cap_counts_changed: "neutral",
};

const AdminEventsTab: Component = () => {
  return (
    <div class="admin-events-tab" data-testid="admin-events-tab">
      <div class="adm-scroll">
        <AdminCard
          title={t("adminEvents.adminEventStream")}
          subtitle={t("adminEvents.liveNoRefresh", { n: adminEvents().length })}
        >
          <ul class="adm-log">
            <For
              each={adminEvents()}
              fallback={
                <li>
                  <AdminEmpty message={t("adminEvents.noEventsYet")} />
                </li>
              }
            >
              {(ev) => (
                <li class="adm-log-row" data-testid={`admin-event-${ev.kind}`}>
                  <time class="adm-log-at">{formatLogInstant(ev.at)}</time>
                  <AdminBadge tone={EVENT_TONE[ev.kind]} class={`kind-${ev.kind}`}>
                    {ev.kind}
                  </AdminBadge>
                  <span class="adm-log-text">{renderEvent(ev)}</span>
                </li>
              )}
            </For>
          </ul>
        </AdminCard>
      </div>
    </div>
  );
};

function renderEvent(ev: WireAdminEvent): string {
  switch (ev.kind) {
    case "circuit_open":
      return t("adminEvents.circuitOpen", {
        network: networkLabel(ev.network_slug, ev.network_id),
        threshold: `${ev.threshold}`,
        cooldown: `${ev.cooldown_ms}`,
      });
    case "circuit_close":
      return t("adminEvents.circuitClose", {
        network: networkLabel(ev.network_slug, ev.network_id),
        reason: ev.reason,
      });
    case "capacity_reject": {
      const reject = {
        flow: ev.flow,
        network: networkLabel(ev.network_slug, ev.network_id),
        error: ev.error,
      };
      return ev.source_ip === null
        ? t("adminEvents.capacityReject", reject)
        : t("adminEvents.capacityRejectIp", { ...reject, ip: ev.source_ip });
    }
    case "visitor_deleted":
      return by(
        t("adminEvents.visitorDeleted", { visitor: visitorLabel(ev.visitor_nick, ev.visitor_id) }),
        ev.actor_user_name,
      );
    case "visitor_reaped":
      return t("adminEvents.visitorReaped", {
        visitor: visitorLabel(ev.visitor_nick, ev.visitor_id),
      });
    case "visitor_share_token_minted":
      // #982 — the actor is not optional here (see the server-side
      // constructor), so it is named outright rather than through
      // `by`, which adds nothing when the name is absent.
      return t("adminEvents.visitorShareTokenMinted", {
        visitor: visitorLabel(ev.visitor_nick, ev.visitor_id),
        name: ev.actor_user_name,
      });
    case "user_share_token_minted":
      // #1306 — no actor to name: this is a self-mint, so "for their own
      // session" is the whole attribution. Worded to be unmistakable
      // against the line above, which names a third party.
      return t("adminEvents.userShareTokenMinted", { name: ev.user_name });
    case "reaper_swept":
      return t("adminEvents.reaperSwept", { n: ev.count });
    case "upload_reaped":
      return t("adminEvents.uploadReaped", {
        slug: ev.slug,
        subject: `${ev.subject_kind}:${ev.subject_id}`,
      });
    case "uploads_swept":
      return t("adminEvents.uploadsSwept", { n: ev.count });
    case "session_disconnected":
      return by(
        t("adminEvents.sessionDisconnected", {
          subject: `${ev.subject_kind}:${ev.subject_id}`,
          network: networkLabel(ev.network_slug, ev.network_id),
        }),
        ev.actor_user_name,
      );
    case "session_terminated":
      return by(
        t("adminEvents.sessionTerminated", {
          subject: `${ev.subject_kind}:${ev.subject_id}`,
          network: networkLabel(ev.network_slug, ev.network_id),
        }),
        ev.actor_user_name,
      );
    case "network_caps_updated":
      return by(
        t("adminEvents.networkCapsUpdated", {
          network: ev.network_slug,
          visitors: capLabel(ev.max_concurrent_visitor_sessions),
          users: capLabel(ev.max_concurrent_user_sessions),
          perIp: capLabel(ev.max_per_ip),
        }),
        ev.actor_user_name,
      );
    case "circuit_reset":
      return by(
        t("adminEvents.circuitReset", { network: networkLabel(ev.network_slug, ev.network_id) }),
        ev.actor_user_name,
      );
    case "cap_counts_changed":
      // Server-side broadcasts this kind but DOES NOT buffer it in the
      // audit ring (live-projection surface consumed by AdminNetworksTab
      // via the liveCountsByNetworkId signal). The tsc-exhaustive arm
      // exists so adding new kinds to WireAdminEvent stays loud per
      // `feedback_no_silent_drops_closed`; the human-readable label
      // covers the future case where this kind is ever surfaced in
      // the Events tab (e.g. debug snapshot rerun).
      return t("adminEvents.capCountsChanged", {
        network: networkLabel(ev.network_slug, ev.network_id),
        visitors: `${ev.visitors}`,
        visitorsCap: capLabel(ev.max_concurrent_visitor_sessions),
        users: `${ev.users}`,
        usersCap: capLabel(ev.max_concurrent_user_sessions),
      });
    // Admin-panel bucket 4 mutation arms — non-null actor enforced
    // server-side by the `:admin_authn` upstream.
    case "user_created":
      return by(
        t(ev.is_admin ? "adminEvents.userCreatedAdmin" : "adminEvents.userCreated", {
          user: ev.user_name,
        }),
        ev.actor_user_name,
      );
    case "user_updated":
      return by(
        t("adminEvents.userUpdated", { user: ev.user_name, value: `${ev.is_admin}` }),
        ev.actor_user_name,
      );
    case "user_password_changed":
      return by(t("adminEvents.userPasswordChanged", { user: ev.user_name }), ev.actor_user_name);
    case "user_deleted":
      return by(t("adminEvents.userDeleted", { user: ev.user_name }), ev.actor_user_name);
    case "network_created":
      return by(t("adminEvents.networkCreated", { network: ev.network_slug }), ev.actor_user_name);
    case "network_deleted":
      return by(t("adminEvents.networkDeleted", { network: ev.network_slug }), ev.actor_user_name);
    case "server_added":
      return by(
        t("adminEvents.serverAdded", {
          server: `${ev.host}:${ev.port}${ev.tls ? " +tls" : ""}`,
          network: ev.network_slug,
        }),
        ev.actor_user_name,
      );
    case "server_updated":
      return by(
        t("adminEvents.serverUpdated", {
          server: `${ev.host}:${ev.port}${ev.tls ? " +tls" : ""}`,
          network: ev.network_slug,
        }),
        ev.actor_user_name,
      );
    case "server_removed":
      return by(
        t("adminEvents.serverRemoved", {
          server: `${ev.host}:${ev.port}`,
          network: ev.network_slug,
        }),
        ev.actor_user_name,
      );
    case "credential_bound":
      return by(
        t("adminEvents.credentialBound", {
          user: ev.user_name,
          network: ev.network_slug,
          nick: ev.nick,
        }),
        ev.actor_user_name,
      );
    case "credential_updated":
      return by(
        t("adminEvents.credentialUpdated", {
          user: ev.user_name,
          network: ev.network_slug,
          action: ev.session_action,
        }),
        ev.actor_user_name,
      );
    case "credential_unbound":
      return by(
        t("adminEvents.credentialUnbound", { user: ev.user_name, network: ev.network_slug }),
        ev.actor_user_name,
      );
    case "login_throttled":
      // S6 — a credential door's brute-force gate tripped for this source
      // IP. Eight windows across six doors share this event, so the door
      // and the key that crossed are what make it actionable: the fine key
      // says one account is being hammered from that address, the ceiling
      // says the address is spraying across accounts. Both are additive —
      // a row minted before they existed reads as the bare trip.
      return (
        t("adminEvents.loginThrottled", {
          ip: ev.source_ip ?? t("adminEvents.loginThrottledUnknown"),
          failures: `${ev.failures}`,
          time: formatDurationExact(ev.window_ms),
        }) + throttleAttribution(ev.door, ev.scope)
      );
    case "web_session_severed":
      // #630 — a subject's web session was severed for sustained inbound
      // flooding (socket closed + bearer revoked; IRC session untouched).
      return t("adminEvents.webSessionSevered", {
        subject: `${ev.subject_kind} ${ev.subject_id}`,
        failures: `${ev.failures}`,
        time: formatDurationExact(ev.window_ms),
      });
    default:
      return assertNever(ev);
  }
}

function networkLabel(slug: string | null, id: number): string {
  return slug !== null ? slug : `net#${id}`;
}

function visitorLabel(nick: string | null, id: string): string {
  return nick !== null ? nick : id;
}

function capLabel(n: number | null): string {
  return n === null ? "∞" : String(n);
}

/** The whole sentence with who did it, when that is known. */
function by(event: string, name: string | null): string {
  return name === null ? event : t("adminEvents.by", { event, name });
}

// Names the FailureWindow row that shut. `undefined` is the honest
// reading of a pre-upgrade event replayed from the persisted ring, so it
// renders as nothing rather than as a guess. `ip_account` is spelled
// "per-account" and the bare `ip` "per-address" because that difference
// IS the operator's read: one account hammered from an address versus an
// address spraying across accounts.
function throttleAttribution(
  door: AdminEventsWireLoginThrottleDoor | undefined,
  scope: AdminEventsWireLoginThrottleScope | undefined,
): string {
  if (door === undefined) return "";
  if (scope === undefined) return ` [${door}]`;
  return ` [${door}, ${t(scope === "ip_account" ? "adminEvents.throttlePerAccount" : "adminEvents.throttlePerAddress")}]`;
}

export default AdminEventsTab;
