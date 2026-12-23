import type { HomeNetworkRow, MeResponse } from "./api";
import { t } from "./i18n";

// #496 — the home pane's copy, centralised here so the three per-subject
// session-lifetime truths stay honest to the server and unit-testable as a
// pure fn (jsdom can't prove viewport/layout, but it CAN pin exact strings).
// Copy is cic-owned (no-localized-strings-server-side): the server hands cic
// the structured data (`me.kind`, `me.registered`, per-network `{slug, nick}`)
// and cic writes the words.
//
// The facts, each verified against the server (do NOT reword away):
//   * unregistered visitor — 48h sliding inactivity TTL
//     (`Grappa.Visitors @anon_ttl_seconds = 48 * 3600`); on expiry the row +
//     its scrollback are CASCADE-deleted.
//   * registered visitor — TWO separate truths, both true TODAY with NO
//     server change: (a) the identity + scrollback never expire —
//     `Credentials.visitor_registered?/1` (≥1 credential with a committed
//     NickServ secret) short-circuits `Visitors.touch/1` (derived, NOT an
//     `expires_at = NULL` flag); (b) the per-DEVICE auth session STILL slides
//     the SAME 7-day idle window as a user's (`Accounts.authenticate/1` →
//     `check_idle/1` is subject-blind). So the copy MUST name the 7-day device
//     re-login just like the registered-user branch — a flat "won't expire
//     while you're away" was a LIE about the device bearer.
//   * registered user — the IRC connection is kept up indefinitely, but the
//     per-DEVICE auth session slides 7 days of inactivity
//     (`Grappa.Accounts @idle_timeout_seconds = 7 * 24 * 3600`). A flat
//     "your session never expires" is FALSE — the 7-day device login fact
//     must survive any rewrite.

// Req #1 — the universal always-on value prop. Plain language for someone who
// has never heard the word "bouncer": the connection lives on the server, and
// reopening the app is enough to be back in the conversation.
export const HOME_ALWAYS_ON_COPY = t("homeSessionCopy.grappaKeepsConnected");

// Req #3 — the one-line intro above the networks list.
export const HOME_NETWORKS_INTRO_COPY = t("homeSessionCopy.belowIrcNetworks");

// Req #5 — the one-line intro above an operator-curated featured list. Only
// rendered when the list is non-empty (absent list, absent text).
export function homeFeaturedIntroCopy(slug: string): string {
  return t("homeSessionCopy.channelsWorthLook", { network: slug });
}

export type SessionLifetimeCopy = {
  // Stable per-kind hook so the e2e can assert the RENDERED copy for each
  // subject without matching on brittle prose.
  testid: "home-session-user" | "home-session-visitor-registered" | "home-session-visitor-guest";
  text: string;
};

// Req #2 — the per-subject session-lifetime line. `networks` is only read to
// name a registered visitor's nick+network when they're on exactly one (see
// below); the ∞/48h/7-day truth itself keys purely on the subject.
export function homeSessionLifetime(
  me: MeResponse,
  networks: HomeNetworkRow[],
): SessionLifetimeCopy {
  if (me.kind === "user") {
    return {
      testid: "home-session-user",
      text: t("homeSessionCopy.chatStaysConnected"),
    };
  }

  if (me.registered === true) {
    // Registration is identity-wide (`visitor_registered?/1` is true iff ANY
    // network holds a credential with a committed secret). Naming a SPECIFIC
    // "nick on network" is only honest when the visitor is on exactly one
    // network — then that network MUST be the registered one, so naming can't
    // misattribute: a registered credential keeps its network in the attached
    // list (a park does NOT delete the credential, and parked/failed rows still
    // render), so `registered === true` implies ≥1 attached network is the
    // registered one; with exactly one attached, that's it. With zero or
    // several networks we keep the ∞ claim but drop the per-network naming
    // (with several, a second anon network would make "registered on <it>" a
    // lie — we can't tell which is registered client-side).
    const only = networks.length === 1 ? networks[0] : undefined;
    return {
      testid: "home-session-visitor-registered",
      text:
        only === undefined
          ? t("homeSessionCopy.youreRegisteredChat")
          : t("homeSessionCopy.asOn", { nick: only.nick, network: only.slug }),
    };
  }

  return {
    testid: "home-session-visitor-guest",
    text: t("homeSessionCopy.youreChattingGuest"),
  };
}
