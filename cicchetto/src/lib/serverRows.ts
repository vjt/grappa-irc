import { t } from "./i18n";
import { stateCodeText } from "./stateReason";
import type { ScrollbackMetaT } from "./wireTypes";

// Issue 362 — the rows that grappa itself writes in the scrollback. The body is
// a finished English sentence; `meta` has the same facts as a code and values,
// and the sentence of the page's language is written from those. A row that says
// something this file does not know, or an old one with no code, shows its body.

type Fields = Readonly<Record<string, unknown>>;
type Kinds = { number: number; string: string };
type Shape = Readonly<Record<string, keyof Kinds>>;
type Values<S extends Shape> = { readonly [Name in keyof S]: Kinds[S[Name]] };

const isFields = (value: unknown): value is Fields => typeof value === "object" && value !== null;

const has = <S extends Shape>(fields: Fields, shape: S): fields is Fields & Values<S> =>
  Object.entries(shape).every(([name, kind]) => typeof fields[name] === kind);

type Sentence = (event: Fields) => string | null;

// The quotes are around a name that the peer chose, never around our words.
const fileOf = (event: Fields): string =>
  typeof event.file === "string" ? `"${event.file}"` : t("dcc.unnamed");

const failed =
  <S extends Shape>(shape: S, reason: (event: Values<S>) => string): Sentence =>
  (event) =>
    has(event, { nick: "string" }) && has(event, shape)
      ? t("dcc.failed", { nick: event.nick, file: fileOf(event), reason: reason(event) })
      : null;

const declined =
  <S extends Shape>(shape: S, reason: (event: Values<S>) => string): Sentence =>
  (event) =>
    has(event, { nick: "string" }) && has(event, shape)
      ? t("dcc.declined", { nick: event.nick, reason: reason(event) })
      : null;

// `Grappa.Dcc.Report`'s `code` type, one line for each: ReportTest reads the
// keys here and holds the two lists equal. The numbers go in as text, because
// the English of these rows has no separators.
const SENTENCES = {
  dcc_expired: (event) =>
    has(event, { nick: "string" })
      ? t("dcc.expired", { nick: event.nick, file: fileOf(event) })
      : null,
  dcc_connect_refused: failed({}, () => t("dcc.connectRefused")),
  dcc_connect_timeout: failed({}, () => t("dcc.connectTimeout")),
  dcc_idle_timeout: failed({}, () => t("dcc.idleTimeout")),
  dcc_short_transfer: failed({ received: "number", declared: "number" }, (event) =>
    t("dcc.short", { received: `${event.received}`, declared: `${event.declared}` }),
  ),
  dcc_too_slow: failed(
    { received: "number", declared: "number", seconds: "number" },
    ({ received, declared, seconds }) =>
      t("dcc.tooSlow", { received: `${received}`, declared: `${declared}`, n: `${seconds}` }),
  ),
  dcc_tcp: failed({ reason: "string" }, (event) => t("dcc.tcp", { code: event.reason })),
  dcc_fs: failed({ reason: "string" }, (event) => t("dcc.fs", { code: event.reason })),
  dcc_passive: declined({}, () => t("dcc.passive")),
  dcc_subcommand: declined({ verb: "string" }, ({ verb }) => t("dcc.subcommand", { verb })),
  dcc_malformed: declined({}, () => t("dcc.malformed")),
  dcc_address: declined({}, () => t("dcc.address")),
  dcc_too_large: declined({ mb: "number" }, ({ mb }) => t("dcc.tooLarge", { n: `${mb}` })),
  dcc_daily: declined({ n: "number" }, ({ n }) => t("dcc.daily", { n: `${n}` })),
  dcc_spool: declined({}, () => t("dcc.spool")),
  dcc_too_many: declined({}, () => t("dcc.tooMany")),
} satisfies Readonly<Record<string, Sentence>>;

const isKnown = (code: unknown): code is keyof typeof SENTENCES =>
  typeof code === "string" && Object.hasOwn(SENTENCES, code);

/** The sentence of a row that grappa wrote, or null when its body is all we have. */
export function serverRowText(meta: ScrollbackMetaT): string | null {
  const { event, keep_nick: keepNick, link_failure: linkFailure } = meta;
  if (isFields(event)) return isKnown(event.code) ? SENTENCES[event.code](event) : null;
  if (isFields(keepNick) && has(keepNick, { target: "string", numeric: "number" })) {
    return t("server.keepNickGaveUp", { nick: keepNick.target, code: `${keepNick.numeric}` });
  }
  if (isFields(linkFailure) && has(linkFailure, { reason: "string" })) {
    const reason = stateCodeText(linkFailure.code, null) ?? linkFailure.reason;
    return t("server.linkFailure", { reason });
  }
  return null;
}
