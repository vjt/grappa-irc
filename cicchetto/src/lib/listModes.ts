// #1251 — display names for the type-A (list) channel modes.
//
// This file holds LABELS ONLY. Which letters exist, and which of them can be
// queried, is server data: the network's 005 arrives as
// `isupport.listModesQueryable` (see `isupport.ts`), and cic renders exactly
// that set — it never derives it, because the reply-numeric table that makes
// a letter queryable lives on the server.
//
// A letter with no label here still renders (as `+x`), so a server that
// learns a new list mode needs no cic release to be usable.

import { t } from "./i18n";

const LABELS: Record<string, { title: string; inside: string }> = {
  b: { title: t("listModes.b"), inside: t("listModes.inside.b") },
  e: { title: t("listModes.e"), inside: t("listModes.inside.e") },
  I: { title: t("listModes.I"), inside: t("listModes.inside.I") },
  // ircnet: the channel reop list (344/345 RPL_REOPLIST), issue 2116. The
  // one list IRCnet advertises that no other ircd grappa talks to defines.
  R: { title: t("listModes.R"), inside: t("listModes.inside.R") },
  // bahamut/Azzurra: the restrict list (728/729 RPL_RESTRICTLIST).
  z: { title: t("listModes.z"), inside: t("listModes.inside.z") },
  // solanum/Libera: the quiet list, same numerics, different letter.
  q: { title: t("listModes.q"), inside: t("listModes.inside.q") },
};

/** Human label for a list mode: "Bans", or `+x` for a letter we have no name for. */
export function listModeLabel(mode: string): string {
  return LABELS[mode]?.title ?? `+${mode}`;
}

/** The same name inside a sentence: "bans" in English, but "Bans" in German. */
export function listModeInside(mode: string): string {
  return LABELS[mode]?.inside ?? `+${mode}`;
}

/** Modal title for a list mode + channel, e.g. `Bans: #bofh`. */
export function listModeTitle(mode: string, channel: string): string {
  return t("listModes.title", { list: listModeLabel(mode), channel });
}
