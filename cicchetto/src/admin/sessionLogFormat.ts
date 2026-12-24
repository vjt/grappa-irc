import type { AdminSessionLogEntry } from "../lib/api";
import { assertNever } from "../lib/assertNever";
import { formatDurationTight } from "../lib/duration";
import { t } from "../lib/i18n";
import type { SessionLogEvent } from "../lib/wireTypes";

// #1224 — how a lifecycle-log record reads on screen, shared by the
// surfaces that render one: the session log, the Sessions drill-down (a
// live row and its last logged event) and the ended-sessions sub-page
// (rows that are nothing BUT the record).
//
// Extracted from `AdminSessionsTab` rather than copied into the page:
// the two would drift, and "lasted 1h0m" reading differently on two
// screens of the same tab is the kind of drift nobody reports and
// everybody notices.

/** Human label for a lifecycle event kind — cic owns the wording. */
export function eventLabel(event: SessionLogEvent): string {
  switch (event) {
    case "connected":
      return t("adminSessionLog.connected");
    case "registered":
      return t("adminSessionLog.registered");
    case "identified":
      return t("adminSessionLog.identified");
    case "deidentified":
      return t("adminSessionLog.deidentified");
    case "disconnected":
      return t("adminSessionLog.disconnected");
    case "backoff":
      return t("adminSessionLog.backoff");
    case "nick_changed":
      return t("adminSessionLog.nickChanged");
    default:
      return assertNever(event);
  }
}

/** How long an ended session had been up. */
export const renderDuration = (ms: number): string => formatDurationTight(Math.floor(ms / 1000));

/** Why it stopped, and whether the stop was orderly. `null` reason is
 * "the log recorded none", which is not the same as a clean exit. */
export function renderReason(e: AdminSessionLogEntry): string {
  const reason = e.reason ?? t("sessionLogFormat.noReasonRecorded");
  if (e.clean === null) return reason;
  return t(e.clean ? "sessionLogFormat.clean" : "sessionLogFormat.unclean", { reason });
}

/** The one-line form, for a drill-down fact: reason, cleanliness and how
 * long it had been up. Each part is dropped when the row lacks it. */
export function renderEnded(e: AdminSessionLogEntry): string {
  const ended = renderReason(e);
  if (e.duration_ms === null) return ended;
  return t("sessionLogFormat.lasted", { ended, time: renderDuration(e.duration_ms) });
}
