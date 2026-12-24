import { t } from "./i18n";

// Issue 362 — why a network is not connected, in the language of the page. The
// server sends a code and, apart, what the IRC server said. The English of
// `connection_state_reason` is shown when there is no code (a person wrote the
// text, or the server is older than protocol 70) or this file does not know it.

type Reason = {
  connection_state_reason: string | null;
  connection_state_code?: string | null;
  connection_state_detail?: string | null;
};

type Sentence = (detail: string | null) => string | null;

const quoted = (
  key: "server.kLine" | "server.sasl" | "server.killed",
  text: string | null,
): string | null => (text === null ? null : t(key, { text }));

// `Grappa.Networks.Credential`'s `state_code` type, one line for each:
// ConnectionStateTest reads the keys here and holds the two lists equal.
const SENTENCES = {
  static_mapping_no_source: () => t("server.staticMappingNoKnown"),
  static_mapping_no_prefix: () => t("server.staticMappingNoStatic"),
  static_mapping_disarmed: () => t("server.staticMappingSourceAlias"),
  k_line: (text) => quoted("server.kLine", text),
  sasl: (text) => quoted("server.sasl", text),
  killed: (text) => quoted("server.killed", text),
  disconnected_by_admin: () => t("server.disconnectedAdmin"),
  user_disconnect: () => t("server.userDisconnect"),
  link_refused: () => t("server.linkRefused"),
  link_timeout: () => t("server.linkTimeout"),
  link_host_unreachable: () => t("server.linkHostUnreachable"),
  link_network_unreachable: () => t("server.linkNetworkUnreachable"),
  link_reset: () => t("server.linkReset"),
  link_dns: () => t("server.linkDns"),
  link_closed: () => t("server.linkClosed"),
} satisfies Readonly<Record<string, Sentence>>;

const isKnown = (code: unknown): code is keyof typeof SENTENCES =>
  typeof code === "string" && Object.hasOwn(SENTENCES, code);

/** The sentence of a code, or null when the English is all we have. */
export const stateCodeText = (code: unknown, detail: string | null): string | null =>
  isKnown(code) ? SENTENCES[code](detail) : null;

/**
 * Why the network is not connected, or null when nobody said. The reason decides
 * that, not the code: a server rolled back below protocol 70 clears only the reason.
 */
export const stateReasonText = (row: Reason): string | null =>
  row.connection_state_reason === null
    ? null
    : (stateCodeText(row.connection_state_code, row.connection_state_detail ?? null) ??
      row.connection_state_reason);
