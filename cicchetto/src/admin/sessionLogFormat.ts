import type { AdminSessionLogEntry } from "../lib/api";
import { formatDurationTight } from "../lib/duration";

// #1224 — how a lifecycle-log record reads on screen, shared by the two
// surfaces that render one: the Sessions drill-down (a live row whose
// last logged event happens to be a disconnect) and the ended-sessions
// sub-page (rows that are nothing BUT the record).
//
// Extracted from `AdminSessionsTab` rather than copied into the page:
// the two would drift, and "lasted 1h0m" reading differently on two
// screens of the same tab is the kind of drift nobody reports and
// everybody notices.

/** How long an ended session had been up. */
export const renderDuration = (ms: number): string => formatDurationTight(Math.floor(ms / 1000));

/** Why it stopped, and whether the stop was orderly. `null` reason is
 * "the log recorded none", which is not the same as a clean exit. */
export function renderReason(e: AdminSessionLogEntry): string {
  const clean = e.clean === null ? "" : e.clean ? " (clean)" : " (unclean)";
  return `${e.reason ?? "no reason recorded"}${clean}`;
}

/** The one-line form, for a drill-down fact: reason, cleanliness and how
 * long it had been up. Each part is dropped when the row lacks it. */
export function renderEnded(e: AdminSessionLogEntry): string {
  const lasted = e.duration_ms === null ? "" : `, lasted ${renderDuration(e.duration_ms)}`;
  return `${renderReason(e)}${lasted}`;
}
