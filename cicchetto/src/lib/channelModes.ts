import { formatList, t } from "./i18n";
import type { IsupportEntry } from "./isupport";

// #216 — static channel-mode description table + the ISUPPORT→display
// derivation for the /mode modal.
//
// ISUPPORT (CHANMODES + PREFIX) tells cic WHICH mode letters exist on a
// network and their param arity — but NOT what they mean. The human copy
// (a short label + the verbatim HelpServ CMODE help text) is UI text and
// MUST live in cic, never on the wire (CLAUDE.md "no localized strings
// server-side"). This
// module is that copy table plus `availableModes/1`, which folds a
// network's ISUPPORT capability set into the toggle list the modal
// renders.
//
// Scope of the modal's toggles: SIMPLE boolean/param channel modes only —
// CHANMODES type B (key), type C (limit), and type D (flags). It
// deliberately EXCLUDES:
//   - membership modes (PREFIX: o/h/v) — those are per-user, set via
//     /op /voice etc. and the members pane, not a channel-wide toggle.
//   - type A list modes (b/e/I ban/except/invex) — managed as lists via
//     /ban /banlist, not a boolean the modal can meaningfully toggle.

export type ModeInfo = { label: string; desc: string };

// #667 — reconciled with the letters the ircd (azzurra/bahamut) actually
// advertises in its 005 (src/s_misc.c:1275):
//   CHANMODES=bz,k,l,BcdijmMnOprRsStuU
// ⇒ type B `k`, type C `l`, type D `B c d i j m M n O p r R s S t u U`
//   (type A `b z` list modes + PREFIX `o h v` are excluded — see above).
//
// Every `desc` is VERBATIM from the network's HelpServ CMODE helpfile
// (`azzurra/services` → run/data/helpfiles/us/helpserv/cmode), NOT
// paraphrased from the ircd C source — with EXACTLY ONE exception, `+B`
// (MODE_HIDEBANS): it is advertised but ABSENT from the helpfile, so it
// carries authored copy (approved in-channel; see its inline note at the top
// of the table). That verbatim text is what users are already told, so cic
// must MATCH it — and paraphrasing the C source is exactly how `+d` was once
// mislabelled "delayed" (it is MODE_NONICKCHG: no nick change) and `+u` a
// "spam filter" (it blocks PART/QUIT). The `label` is cic's own short UI tag:
// concise but truthful to the `desc`.
//
// Not here, on purpose:
//   `+D` — DELETED: the ircd has no such mode (no `case 'D'`, not in
//        CHANMODES); a phantom entry is what made a reader assume `+d` was
//        its lowercase sibling. Delete, don't rewrite.
//   `+C` (MODE_NOCTCP) — a real ircd mode with helpfile copy but NOT in the
//        advertised CHANMODES, so `availableModes/1` never offers it; kept
//        (harmless, unreachable) and aligned to the helpfile.
//
// Ordered as the helpfile lists them (case-insensitive) for easy audit.
const MODE_DESCRIPTIONS: Record<string, ModeInfo> = {
  // #667 — the SOLE non-verbatim entry. MODE_HIDEBANS (`+B`) is advertised
  // (type D) but ABSENT from the HelpServ CMODE helpfile, so it has no
  // verbatim text to match; this copy is authored, approved by vjt in-channel
  // (2026-08-02). It is faithful to the ircd behaviour: the ban list is
  // withheld from non-privileged users (bahamut src/channel.c:1559) and
  // MODE +b/-b are routed to channel operators only (src/channel.c:3609,
  // 3634). Every OTHER entry below is verbatim from the helpfile.
  B: { label: t("channelMode.B"), desc: t("channelMode.BDesc") },
  c: { label: t("channelMode.c"), desc: t("channelMode.cDesc") },
  C: { label: t("channelMode.C"), desc: t("channelMode.CDesc") },
  d: { label: t("channelMode.d"), desc: t("channelMode.dDesc") },
  i: { label: t("channelMode.i"), desc: t("channelMode.iDesc") },
  j: { label: t("channelMode.j"), desc: t("channelMode.jDesc") },
  k: { label: t("channelMode.k"), desc: t("channelMode.kDesc") },
  l: { label: t("channelMode.l"), desc: t("channelMode.lDesc") },
  m: { label: t("channelMode.m"), desc: t("channelMode.mDesc") },
  M: { label: t("channelMode.M"), desc: t("channelMode.MDesc") },
  n: { label: t("channelMode.n"), desc: t("channelMode.nDesc") },
  O: { label: t("channelMode.O"), desc: t("channelMode.ODesc") },
  p: { label: t("channelMode.p"), desc: t("channelMode.pDesc") },
  r: { label: t("channelMode.r"), desc: t("channelMode.rDesc") },
  R: { label: t("channelMode.R"), desc: t("channelMode.RDesc") },
  s: { label: t("channelMode.s"), desc: t("channelMode.sDesc") },
  S: { label: t("channelMode.S"), desc: t("channelMode.SDesc") },
  t: { label: t("channelMode.t"), desc: t("channelMode.tDesc") },
  u: { label: t("channelMode.u"), desc: t("channelMode.uDesc") },
  U: { label: t("channelMode.U"), desc: t("channelMode.UDesc") },
};

/**
 * Human copy for a mode letter. Unknown letters (a network advertises a
 * vendor mode cic doesn't know) get a generic label so the modal renders
 * them without crashing — the operator still sees the letter and can
 * toggle it.
 */
export function modeDescription(letter: string): ModeInfo {
  return (
    MODE_DESCRIPTIONS[letter] ?? {
      label: t("channelMode.mode", { letter }),
      desc: t("channelMode.channelModeNo"),
    }
  );
}

export type AvailableMode = {
  letter: string;
  label: string;
  desc: string;
  /** Takes a parameter when SET (`+k <key>` / `+l <n>`): type B or C. */
  takesParam: boolean;
  /**
   * Takes a parameter when UNSET too (`-k <key>`): type B only. Type C
   * (`-l`) and type D flags unset bare. #240 — the modal sends the
   * current value as the `-` arg for type-B modes (bahamut requires it)
   * but a bare `-<letter>` for type C.
   */
  paramOnUnset: boolean;
};

/**
 * The list of togglable channel modes for a network, derived from its
 * ISUPPORT capability set. Includes CHANMODES type B (always-param),
 * type C (set-only-param), and type D (flags); EXCLUDES type A list
 * modes and PREFIX membership modes (see module doc). Each entry carries
 * the human copy + whether toggling it ON requires a parameter value.
 * Sorted by label for a stable modal layout.
 */
export function availableModes(isupport: IsupportEntry): AvailableMode[] {
  const { b, c, d } = isupport.chanmodes;
  const paramModes = new Set([...b, ...c]);
  const unsetParamModes = new Set(b); // type B keeps its arg on `-`.
  const letters = [...b, ...c, ...d];

  return letters
    .map((letter) => {
      const info = modeDescription(letter);
      return {
        letter,
        label: info.label,
        desc: info.desc,
        takesParam: paramModes.has(letter),
        paramOnUnset: unsetParamModes.has(letter),
      };
    })
    .sort((x, y) => x.label.localeCompare(y.label));
}

/**
 * Normalise a user-typed mode parameter (a channel key or member limit)
 * into a single wire token, or `null` when it is unusable. Trims
 * surrounding whitespace and rejects an empty result or one containing
 * internal whitespace — an IRC MODE parameter is ONE space-delimited
 * token, so an embedded space would split into two args and set garbage.
 * The ircd remains the authority on value validity (a non-numeric `+l`,
 * a too-long key); this guard only stops the obviously-malformed frame.
 */
export function sanitizeModeParam(value: string): string | null {
  const trimmed = value.trim();
  if (trimmed.length === 0) return null;
  if (/\s/.test(trimmed)) return null;
  return trimmed;
}

// #1302 — the per-USER membership levels PREFIX advertises, named. Kept
// apart from MODE_DESCRIPTIONS above, which is deliberately channel-mode
// only (see module doc): a membership mode needs a NAME for the level it
// grants, not a helpfile paragraph about a channel-wide toggle.
//
// The letters are the conventional ones (`q` founder, `a` admin/protected,
// `o` ops, `h` halfop, `v` voice); the SIGILS are not listed here on
// purpose. A sigil is per-network and is resolved through the network's own
// PREFIX map — hardcoding `~&@%+` anywhere is the exact duplication of the
// 005 this issue exists to delete.
const MEMBERSHIP_MODE_NAMES: Record<string, string> = {
  q: t("channelMode.q"),
  a: t("channelMode.a"),
  o: t("channelMode.o"),
  h: t("channelMode.h"),
  v: t("channelMode.v"),
};

/**
 * Names the membership level a sigil stands for on THIS network, by reverse
 * lookup through its PREFIX map. Two degradations, both deliberate: a letter
 * nobody named renders as `mode +<letter>` (the same generic shape
 * `modeDescription` uses), and a sigil the network never advertised renders
 * as itself — cic knows nothing about it and must not invent a level.
 *
 * A reverse lookup on PREFIX is safe; reading RANK out of it is NOT — the
 * map crosses the wire alphabetical by mode letter (see `editorSigils`).
 */
export function membershipLevelName(sigil: string, prefix: Record<string, string>): string {
  const letter = Object.keys(prefix).find((l) => prefix[l] === sigil);
  if (letter === undefined) return sigil;
  return MEMBERSHIP_MODE_NAMES[letter] ?? t("channelMode.mode", { letter });
}

/**
 * The out-of-sight description for a STATUSMSG badge (#1302): what the row's
 * visible sigils MEAN on this network. The visible row shows the sigils
 * themselves — one vocabulary on every network, nothing to maintain per
 * sigil — so this string is the whole of the badge's `title` and its
 * accessible name, which is all a screen reader would otherwise get from a
 * bare `@`.
 *
 * `run` is the WHOLE peeled STATUSMSG run (`@+`, not `@`) per #1303: such a
 * target reaches the union of the levels, so every one of them is named.
 * "only" is the load-bearing word — it says the row did NOT reach the whole
 * channel, which is the fact the badge exists to carry.
 */
export function statusmsgDescription(run: string, prefix: Record<string, string>): string {
  const names = [...run].map((sigil) => membershipLevelName(sigil, prefix));
  return t("channelMode.deliveredOnly", { modes: formatList(names) });
}

/**
 * The set of membership sigils that grant channel-mode EDITING on a
 * network, derived from its ISUPPORT PREFIX. Editing is allowed for
 * halfop (`%`) and everything that outranks op (`@`) — founder (`~`),
 * admin/protected (`&`), op — but NOT voice (`+`) or plain.
 *
 * Rank comes from `prefixOrder`, the mode letters in the order the network
 * ADVERTISED them, so the editor set is every letter at index ≤ op's, plus
 * halfop. Deriving from the network's own order (instead of a hardcoded
 * `@`/`%`) means a founder/admin who does NOT also hold `@` still gets an
 * editable modal on networks that separate those roles — the very
 * PREFIX-rich networks this feature adds support for. The ircd remains the
 * real authority (it rejects an unauthorized MODE); a slightly-permissive
 * gate only avoids wrongly greying out a legit founder.
 *
 * #1302 — this used to read `Object.values(isupport.prefix)` as the rank
 * order, and its docstring said so. It is not one: the map arrives as a
 * JSON object keyed alphabetically by mode letter, which on
 * `PREFIX=(qaohv)~&@%+` puts `o` in the MIDDLE — so a founder who was not
 * also op fell below the cut and got handed the greyed-out modal this
 * function exists to prevent. It survived unseen because on Azzurra
 * `(ohv)` sorts to `h,o,v`, which coincides with rank, and the single case
 * that would differ is re-admitted by the halfop branch below: the network
 * grappa runs on is precisely the one that hides the defect.
 */
export function editorSigils(isupport: IsupportEntry): Set<string> {
  const opIdx = isupport.prefixOrder.indexOf("o");
  const out = new Set<string>();
  if (opIdx === -1) {
    // No op mode advertised (non-standard), or no order published at all (a
    // server older than the field) — fall back to the classic op/halfop
    // pair so the gate never opens to everyone. Inferring an order from the
    // map is the bug above; an unknown rank stays unknown.
    out.add("@");
    out.add("%");
    return out;
  }
  // Everything at or above op rank (index ≤ opIdx in the high-first list).
  for (const letter of isupport.prefixOrder.slice(0, opIdx + 1)) {
    const sigil = isupport.prefix[letter];
    if (sigil !== undefined) out.add(sigil);
  }
  // Halfop, if the network has one, also edits.
  if (isupport.prefix.h !== undefined) out.add(isupport.prefix.h);
  return out;
}
