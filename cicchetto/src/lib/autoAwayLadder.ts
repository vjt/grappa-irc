import { minutesOrSeconds } from "./duration";
import { t } from "./i18n";

// issue 2359 — the auto-away ladder and its words, shared by the two
// controls that offer it: the user's own pick (`SettingsDrawer`) and the
// admin's site default (`AdminSettingsTab`).
//
// #348 chose the rungs. Deliberately coarse: they answer "how long before
// my friends see me as away", and anything between them is what the
// drawer's custom entry is for. The server holds the same ladder (plus
// `0` = off) as the closed set its admin door accepts —
// `Grappa.ServerSettings` `@auto_away_default_seconds_ladder` — so a rung
// added here and not there is refused with a 422, loudly.
export const AUTO_AWAY_PRESETS: ReadonlyArray<{ seconds: number; label: string }> = [
  60, 300, 600, 1800, 3600,
].map((seconds) => ({ seconds, label: formatAutoAwaySeconds(seconds) }));

// Words for an auto-away window in the wire's encoding: seconds, `0` = off.
// In the largest unit that divides it exactly, so no value is ever rounded into
// a different one: the boot fallback is operator config and need not sit on the
// ladder (the integration env runs 2s).
export function formatAutoAwaySeconds(seconds: number): string {
  if (seconds === 0) return t("autoAwayLadder.off");
  if (seconds % 3600 === 0) return t("autoAwayLadder.hour", { n: `${seconds / 3600}` });
  return minutesOrSeconds(seconds);
}

// The drawer's "no preference" entry. `null` = the server did not say (a
// server before protocol 39, or no snapshot yet): the bare label, never a
// guessed number — a copy of the server's default here would go stale the
// day it moves, which is why #348 shipped the label bare in the first place.
export function siteDefaultLabel(seconds: number | null): string {
  return seconds === null
    ? t("autoAwayLadder.useSiteDefault")
    : t("autoAwayLadder.useSiteDefault2", { time: formatAutoAwaySeconds(seconds) });
}
