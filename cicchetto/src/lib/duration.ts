import { t } from "./i18n";

// How long something lasted, and how long ago it was: the one place that writes
// a span of time. The server emits only typed seconds, milliseconds and ISO
// instants. The words are keys of the catalogue and not `Intl.DurationFormat`,
// which some browsers that we support do not have (issue 362).
//
// Every number goes in as text, `${n}`: a span has no separator, "1234d 0h".

/**
 * Format an elapsed span (in whole seconds) as a compact human string:
 *   <60s → "45s"; <60m → "12m"; <24h → "4h 12m"; else → "2d 3h".
 * Returns null for a null input so callers can `<Show>`-gate the row.
 */
export function formatDuration(seconds: number): string;
export function formatDuration(seconds: number | null): string | null;
export function formatDuration(seconds: number | null): string | null {
  if (seconds === null) return null;
  if (seconds < 3600) return formatAge(seconds);
  const hours = Math.floor(seconds / 3600);
  if (hours < 24) {
    return t("duration.hM", { h: `${hours}`, m: `${Math.floor(seconds / 60) % 60}` });
  }
  return t("duration.dH", { d: `${Math.floor(hours / 24)}`, h: `${hours % 24}` });
}

/** The same without the space, for a column: "1h0m", "2d3h". */
export function formatDurationTight(seconds: number): string {
  if (seconds < 3600) return formatAge(seconds);
  const hours = Math.floor(seconds / 3600);
  if (hours < 24) {
    return t("duration.hMTight", { h: `${hours}`, m: `${Math.floor(seconds / 60) % 60}` });
  }
  return t("duration.dHTight", { d: `${Math.floor(hours / 24)}`, h: `${hours % 24}` });
}

/** The largest unit alone: "45s", "12m", "4h", "2d". */
export function formatAge(seconds: number): string {
  if (seconds < 60) return t("duration.s", { n: `${seconds}` });
  if (seconds < 3600) return t("duration.m", { n: `${Math.floor(seconds / 60)}` });
  if (seconds < 86_400) return t("duration.h", { n: `${Math.floor(seconds / 3600)}` });
  return t("duration.d", { n: `${Math.floor(seconds / 86_400)}` });
}

export const formatMilliseconds = (ms: number): string => t("duration.ms", { n: `${ms}` });

/**
 * The span of a raw event log, where a short one is the story: "250ms",
 * "1m 5s", "2h". The seconds are rounded, a zero is left out, and the hours
 * have no end.
 */
export function formatDurationExact(ms: number): string {
  if (ms < 1000) return formatMilliseconds(ms);
  const seconds = Math.round(ms / 1000);
  const [s, m, h] = [seconds % 60, Math.floor(seconds / 60) % 60, Math.floor(seconds / 3600)];
  if (seconds < 60) return t("duration.s", { n: `${s}` });
  if (h === 0) {
    return s === 0 ? t("duration.m", { n: `${m}` }) : t("duration.mS", { m: `${m}`, s: `${s}` });
  }
  return m === 0 ? t("duration.h", { n: `${h}` }) : t("duration.hM", { h: `${h}`, m: `${m}` });
}

/**
 * A limit in words, never rounded: "5 minutes", or "90 seconds" when it is no
 * whole number of minutes. `formatDuration` cuts 90 seconds to "1m", which would
 * tell a person that a clip of 75 seconds is over a limit of a minute.
 */
export function minutesOrSeconds(seconds: number): string {
  return seconds % 60 === 0
    ? t("autoAwayLadder.minute", { n: `${seconds / 60}` })
    : t("autoAwayLadder.second", { n: `${seconds}` });
}

/** How long ago `iso` was: "just now" under a minute, then "5m ago", "3h ago", "2d ago". */
export function timeAgo(iso: string): string {
  const minutes = Math.floor((Date.now() - new Date(iso).getTime()) / 60_000);
  if (minutes < 1) return t("directory.justNow");
  if (minutes < 60) return t("directory.mAgo", { n: `${minutes}` });
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return t("directory.hAgo", { n: `${hours}` });
  return t("directory.dAgo", { n: `${Math.floor(hours / 24)}` });
}

/**
 * Format the span between a wire ISO-8601 instant and `nowMs` (epoch ms)
 * as a human duration — e.g. a network's `connection.connected_at`
 * rendered as "connected for 4h 12m".
 *
 * Returns null for a null or unparseable timestamp (prefer omitting the
 * row over a confident-wrong value, per the #474 facts-only rule). A
 * future timestamp (clock skew) clamps to "0s" rather than going negative.
 */
export function formatDurationSince(iso: string | null, nowMs: number): string | null {
  if (iso === null) return null;
  const thenMs = Date.parse(iso);
  if (Number.isNaN(thenMs)) return null;
  const seconds = Math.max(0, Math.floor((nowMs - thenMs) / 1000));
  return formatDuration(seconds);
}
