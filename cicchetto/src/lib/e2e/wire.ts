// issue 2430 — wire v2: the payloads of the E2E verbs and the encodings
// around them. The spec is docs/E2E_PROTOCOL.md (issue 2691); the vectors
// every implementation is held to are in ./vectors/, which grappa's ExUnit
// and shottino's test_e2e.c read too.
//
// A payload is a JSON object sent as its compact text (`JSON.stringify`, no
// spaces): grappa cuts that text into
// `\x01E2E <VERB> <msgid> <i>/<n> <from> <to> <chunk>\x01` lines and joins
// the chunks back on the way in, so cic never sees a fragment. Every string
// inside is base64 or punctuation, so nothing in it needs escaping for IRC.
// Keys and signatures are standard base64 WITHOUT padding, as vodozemac
// prints them; only a device id is base64url.

import { type ByNick, nicksFrom } from "./byNick";
import type { FileInner } from "./fileInner";
import type { Olm } from "./olm";

// The nick fold lives with the nick-keyed records now (`byNick`): the
// wire module imports the brand from there, and re-exports the fold so
// every existing `from "./wire"` site keeps working.
export { fold } from "./byNick";

/** The verbs cic sends through grappa's send door (it never sends KEYS: grappa answers KEYREQ). */
export type SendVerb = "keyreq" | "pkmsg" | "msg" | "nack";
/** The verbs grappa delivers to cic (it never delivers KEYREQ). */
export type ReceiveVerb = "keys" | "pkmsg" | "msg" | "nack";
/** The verbs that carry an encrypted message: to a peer's devices, and a copy to a sibling's. */
export type MessageVerb = Extract<SendVerb, "pkmsg" | "msg">;

export const WIRE_VERSION = 2;
/** What a device signs to vouch for its curve key and its master: `E.sign(ID_SIG_PREFIX + K + ":" + M)`. */
export const ID_SIG_PREFIX = "irc-e2e:v2:id:";
/** Unchanged from v1: `E.sign(OTK_SIG_PREFIX + O)`. */
export const OTK_SIG_PREFIX = "irc-e2e:v1:otk:";
/** `M.sign(LIST_SIG_PREFIX + N + ":" + E1 + "," + E2 …)`, see `listSigText`. */
export const LIST_SIG_PREFIX = "irc-e2e:v2:list:";
/** The certificate of a device: `C = M.sign(CERT_PREFIX + N + ":" + E)`, see `certSigText`. */
export const CERT_PREFIX = "irc-e2e:v2:dev:";
/** The binding of a PKMSG's sender to its recipient, see `fb`. */
export const BIND_PREFIX = "irc-e2e:v2:bind:";
/**
 * The most devices a list on the wire may name, and the most bodies one
 * message carries (wire v2): what a receiver takes. A list of 4 that an
 * older client signed, or a bot's message to 4 of a user's devices, still
 * reads; raising it would be a new wire version.
 */
export const MAX_DEVICES = 4;
/**
 * The most devices one identity holds (grappa's `DeviceList.max_devices/0`,
 * issue 2576): pairing a fourth asks to revoke one first. Below the wire's
 * `MAX_DEVICES`, so every list signed here is one any receiver takes. Each
 * device costs a body, about one IRC line, on every message to the user and
 * on every order challenge, whose window that time comes out of.
 */
export const DEVICE_CAP = 3;

const MAX_VER = 2 ** 31 - 1;
const DID = /^[A-Za-z0-9_-]{11}$/;

/** A signed identity block: the Curve25519 key, claimed by the Ed25519 key. */
export type IdBlock = { curve25519: string; ed25519: string; sig: string };
/** A master's list of device Ed25519 keys at one version, with the master's signature. */
export type SignedList = { ver: number; devices: string[]; sig: string };
/** The master block of KEYS and `t:list`: the master key and its signed list. */
export type MasterList = {
  ed25519: string;
  list: { ver: number; devices: string[] };
  sig: string;
};
/**
 * The master block of a PKMSG: the master key, its certificate for the
 * sending device, and the list version the certificate names.
 */
export type MasterCert = { ed25519: string; cert: string; ver: number };
export type KeysEntry = { id: IdBlock; otk: { key: string; fallback: boolean; sig: string } };
export type KeysPayload = { master: MasterList; devices: KeysEntry[] };
/** `bodies` maps a recipient did to the Olm body for it. */
export type PkmsgPayload = { id: IdBlock; master: MasterCert; bodies: Record<string, string> };
export type MsgPayload = { ck: string; bodies: Record<string, string> };
export type NackPayload = { ref: string };
/**
 * The inner message of a copy (S1): the text `body` a device of the account
 * sent `peer`, encrypted to the account's other devices; a pre-key body adds
 * `fb`, as one to a peer does. An attachment (issue 2517) rides `file`, and
 * its `body` is then empty: the copy says what the peer got, not words.
 */
export type CopyInner = { t: "copy"; peer: string; body: string; file?: FileInner };

/** A payload that does not decode, or lacks a field its verb needs. */
export class PayloadError extends Error {}

const encoder = new TextEncoder();

/** Standard base64 of `bytes`, unpadded, as vodozemac prints it. */
export function base64Unpadded(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/=+$/, "");
}

/** Base64url (RFC 4648 §5) of `bytes`, unpadded: the spelling of a did. */
export function base64Url(bytes: Uint8Array): string {
  return base64Unpadded(bytes).replace(/\+/g, "-").replace(/\//g, "_");
}

/** The bytes of standard base64, padded or not. Throws PayloadError on anything else. */
export function unbase64(text: string): Uint8Array<ArrayBuffer> {
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(text)) throw new PayloadError("not base64");
  const bare = text.replace(/=+$/, "");
  let binary: string;
  try {
    binary = atob(bare + "=".repeat((4 - (bare.length % 4)) % 4));
  } catch {
    throw new PayloadError("not base64");
  }
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

/** A payload object as the send door takes it: its compact JSON text. */
export function encodePayload(payload: object): string {
  return JSON.stringify(payload);
}

/** A payload as grappa delivered it, parsed to its JSON object. `NaN` and `Infinity` are not JSON: they throw. */
export function decodePayload(text: string): Record<string, unknown> {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    throw new PayloadError("undecodable payload");
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new PayloadError("payload is not a JSON object");
  }
  return value as Record<string, unknown>;
}

/**
 * The device id of an Ed25519 key: base64url of the first 8 bytes of SHA-256
 * over the RAW 32 key bytes, never over the key's base64 text. A routing
 * label only; no trust rests on it. Throws when `ed25519` is not a key.
 */
export function did(olm: Olm, ed25519: string): string {
  return base64Url(olm.sha256(unbase64(olm.canonical_ed25519(ed25519))).slice(0, 8));
}

/**
 * The `fb` binding of a PKMSG body: the first 16 bytes of SHA-256 over the
 * sender's and the recipient's device keys, in that order, unpadded base64.
 */
export function fb(olm: Olm, fromE: string, toE: string): string {
  return base64Unpadded(olm.sha256(encoder.encode(`${BIND_PREFIX}${fromE}:${toE}`)).slice(0, 16));
}

/** The text a device signs for its id block (S1): its curve key, then the master it vouches for. */
export function idSigText(curve25519: string, master: string): string {
  return `${ID_SIG_PREFIX}${curve25519}:${master}`;
}

/** The text a master signs for a list: `N` in decimal, the keys in array order. */
export function listSigText(ver: number, devices: string[]): string {
  return `${LIST_SIG_PREFIX}${ver}:${devices.join(",")}`;
}

/**
 * The text a master signs for one of its devices: the version `N` of the
 * first list that held the device, in decimal as a list spells it, then the
 * device's key.
 */
export function certSigText(ver: number, ed25519: string): string {
  return `${CERT_PREFIX}${ver}:${ed25519}`;
}

/** The text a device signs for one of its one-time keys (S2, unchanged from v1): the prefix, then the key. */
export function otkSigText(key: string): string {
  return `${OTK_SIG_PREFIX}${key}`;
}

/**
 * Whether `ver` is a version as the wire takes one, a list's or a
 * certificate's: an integer value in 1..2^31-1. Judges the parsed value, so
 * `1.0` is 1 and `true` is not an integer.
 */
export function validVer(ver: unknown): ver is number {
  return typeof ver === "number" && Number.isInteger(ver) && ver >= 1 && ver <= MAX_VER;
}

/**
 * Whether a master block obeys the list rules and its own signature: 1 to
 * `MAX_DEVICES` canonical keys, sorted strictly ascending in plain string
 * order, no two with the same did, `ver` valid (`validVer`), and `sig` the
 * master's over `listSigText`.
 */
export function validMasterList(olm: Olm, m: MasterList): boolean {
  const { ver, devices } = m.list;
  if (!Array.isArray(devices) || devices.length < 1 || devices.length > MAX_DEVICES) return false;
  if (!validVer(ver)) return false;
  for (let i = 1; i < devices.length; i++) {
    if (!((devices[i - 1] as string) < (devices[i] as string))) return false;
  }
  const dids = new Set<string>();
  try {
    for (const key of devices) {
      if (olm.canonical_ed25519(key) !== key) return false;
      dids.add(did(olm, key));
    }
    if (olm.canonical_ed25519(m.ed25519) !== m.ed25519) return false;
  } catch {
    return false;
  }
  if (dids.size !== devices.length) return false;
  return olm.verify_ed25519(m.ed25519, listSigText(ver, devices), m.sig);
}

function str(obj: Record<string, unknown>, field: string): string {
  const value = obj[field];
  if (typeof value !== "string") throw new PayloadError(`missing ${field}`);
  return value;
}

function obj(parent: Record<string, unknown>, field: string): Record<string, unknown> {
  const value = parent[field];
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new PayloadError(`missing ${field}`);
  }
  return value as Record<string, unknown>;
}

function version(payload: Record<string, unknown>): void {
  if (payload.v !== WIRE_VERSION) throw new PayloadError("unsupported version");
}

function idBlock(parent: Record<string, unknown>): IdBlock {
  const id = obj(parent, "id");
  return { curve25519: str(id, "curve25519"), ed25519: str(id, "ed25519"), sig: str(id, "sig") };
}

/** The master block of KEYS and `t:list`, shape only: `validMasterList` judges it. */
export function parseMasterList(master: Record<string, unknown>): MasterList {
  const list = obj(master, "list");
  const { ver, devices } = list;
  if (typeof ver !== "number") throw new PayloadError("missing ver");
  if (!Array.isArray(devices) || !devices.every((d) => typeof d === "string")) {
    throw new PayloadError("missing devices");
  }
  return {
    ed25519: str(master, "ed25519"),
    list: { ver, devices: devices as string[] },
    sig: str(master, "sig"),
  };
}

function bodies(payload: Record<string, unknown>): Record<string, string> {
  const raw = obj(payload, "bodies");
  const entries = Object.entries(raw);
  if (entries.length < 1 || entries.length > MAX_DEVICES) throw new PayloadError("bad bodies");
  const out: Record<string, string> = {};
  for (const [key, body] of entries) {
    if (!DID.test(key) || typeof body !== "string") throw new PayloadError("bad bodies");
    out[key] = body;
  }
  return out;
}

export function parseKeys(payload: Record<string, unknown>): KeysPayload {
  version(payload);
  const devices = payload.devices;
  if (!Array.isArray(devices) || devices.length > MAX_DEVICES)
    throw new PayloadError("missing devices");
  return {
    master: parseMasterList(obj(payload, "master")),
    devices: devices.map((entry): KeysEntry => {
      if (typeof entry !== "object" || entry === null || Array.isArray(entry)) {
        throw new PayloadError("bad device entry");
      }
      const e = entry as Record<string, unknown>;
      const otk = obj(e, "otk");
      return {
        id: idBlock(e),
        otk: { key: str(otk, "key"), fallback: otk.fallback === true, sig: str(otk, "sig") },
      };
    }),
  };
}

export function parsePkmsg(payload: Record<string, unknown>): PkmsgPayload {
  version(payload);
  const master = obj(payload, "master");
  const { ver } = master;
  if (!validVer(ver)) throw new PayloadError("bad ver");
  return {
    id: idBlock(payload),
    master: { ed25519: str(master, "ed25519"), cert: str(master, "cert"), ver },
    bodies: bodies(payload),
  };
}

export function parseMsg(payload: Record<string, unknown>): MsgPayload {
  version(payload);
  return { ck: str(payload, "ck"), bodies: bodies(payload) };
}

export function parseNack(payload: Record<string, unknown>): NackPayload {
  version(payload);
  return { ref: str(payload, "ref") };
}

// --- channel E2E (wire v4, CLIENT_PROTOCOL §4f "Channel messages") --------
//
// A channel message's payload is the v4 group shape: ONE AEAD key per
// channel epoch, shared by every member of the epoch, not one key per
// sender. `ch` is the folded channel name, `sid` the epoch id, `body` the
// AES-GCM ciphertext (nonce prepended, base64 unpadded), `sig` the sender's
// Ed25519 device signature over `channelSigText(ch, sid, body)`. The
// plaintext inside `body` is itself a typed inner message, the DM
// convention (`t` names it): `{"t":"text","c":0,"body":"..."}` for a chat
// message, `{"t":"grotate","c":0,"sid":"...","key":"..."}` for a periodic
// rotation (see `groupSessions.ts`). `c` is the per-sender counter: it
// lives INSIDE the authenticated part — the AEAD ciphertext and the
// signature both cover it — and the envelope carries no plaintext
// counter at all. Raw text is never a channel plaintext: without the `t`
// the rotation message and a chat message are indistinguishable, and a
// chat message that happens to parse as a rotation would be eaten as key
// material. A key request is an envelope of its own, `t: "keyreq"`, with
// no ciphertext and no signature: a newcomer asking the channel for the
// epoch key.
export const GROUP_WIRE_VERSION = 4;
/** What a device signs a channel message with: `E.sign(CHANNEL_SIG_PREFIX + ch + ":" + sid + ":" + body)`. */
export const CHANNEL_SIG_PREFIX = "irc-e2e:v4:chan:";

/** The text a device signs for a channel message: the folded channel, the epoch, the body as sent. */
export function channelSigText(ch: string, sid: string, body: string): string {
  return `${CHANNEL_SIG_PREFIX}${ch}:${sid}:${body}`;
}

/** The v4 group payload of a channel `:msg` (see §4f). */
export type ChannelPayload = {
  v: 4;
  t: "msg";
  ch: string;
  sid: string;
  body: string;
  sig: string;
};

export function parseChannelPayload(payload: Record<string, unknown>): ChannelPayload {
  if (payload.v !== GROUP_WIRE_VERSION) throw new PayloadError("unsupported version");
  if (payload.t !== "msg") throw new PayloadError("not a channel message");
  const ch = str(payload, "ch");
  const sid = str(payload, "sid");
  const body = str(payload, "body");
  const sig = str(payload, "sig");
  if (ch === "" || sid === "" || body === "" || sig === "") {
    throw new PayloadError("empty channel field");
  }
  return { v: GROUP_WIRE_VERSION, t: "msg", ch, sid, body, sig };
}

/** The v4 key-request envelope of a channel `:msg` (see §4f). */
export type ChannelKeyreqPayload = { v: 4; t: "keyreq"; ch: string };

export function parseChannelKeyreqPayload(payload: Record<string, unknown>): ChannelKeyreqPayload {
  if (payload.v !== GROUP_WIRE_VERSION) throw new PayloadError("unsupported version");
  if (payload.t !== "keyreq") throw new PayloadError("not a key request");
  const ch = str(payload, "ch");
  if (ch === "") throw new PayloadError("empty channel field");
  return { v: GROUP_WIRE_VERSION, t: "keyreq", ch };
}

/**
 * The key of a channel epoch, carried inside the pairwise Olm DM to a
 * member (`{"t":"gkey","ch":"#grappa","sid":"...","key":"...","holders":["..."]}`):
 * `key` is the 32-byte epoch key (base64), `sid` the epoch it opens,
 * `holders` the dids of every device that received this epoch key (the
 * distributor's roster snapshot at distribution time, in dids — never
 * nicks). `holderNicks`, when present, names which nick each holder did
 * belongs to (`{folded nick: [did, ...]}`): a holder that reads the
 * inner learns the mapping, so any holder can tell a departed member's
 * dids from a presence event naming only the nick. `sentTo`, when
 * present, names the folded nicks the key was DM'd to whose device lists
 * were unknown at distribution time: they may still receive it (the
 * engine resolves their keys lazily), so they count as holders-to-be
 * until their dids land. `minter`, when present, names the did that
 * minted the epoch, so a re-distributed key still names its minter
 * rather than its re-distributor. Never sent in the clear, never
 * through the server.
 */
export type GkeyInner = {
  t: "gkey";
  ch: string;
  sid: string;
  key: string;
  holders: string[];
  /**
   * The epoch's sequence number: 0 for a first epoch, +1 per rotation.
   * A gkey imports only as a first epoch at seq 0, or as a successor
   * at exactly the held seq + 1, or as a same-seq rival that wins the
   * minter tie-break: any other seq is dropped, never stored.
   */
  seq: number;
  /**
   * The did that minted the epoch. Absent on a gkey sealed before the
   * field existed: the importer then reads the sender as the minter.
   */
  minter?: string;
  holderNicks?: ByNick<string[]>;
  sentTo?: string[];
};

export function parseGkeyInner(inner: Record<string, unknown>): GkeyInner {
  if (inner.t !== "gkey") throw new PayloadError("not a gkey");
  const ch = str(inner, "ch");
  const sid = str(inner, "sid");
  const key = str(inner, "key");
  if (ch === "" || sid === "" || key === "") throw new PayloadError("empty gkey field");
  const holders = inner.holders;
  if (
    !Array.isArray(holders) ||
    holders.length === 0 ||
    !holders.every((h) => typeof h === "string" && h !== "")
  ) {
    throw new PayloadError("bad holders");
  }
  // An inner sealed before `seq` existed opens as a first epoch.
  const seq = inner.seq;
  if (seq !== undefined && (typeof seq !== "number" || !Number.isInteger(seq) || seq < 0)) {
    throw new PayloadError("bad seq");
  }
  const parsed: GkeyInner = {
    t: "gkey",
    ch,
    sid,
    key,
    holders: holders as string[],
    seq: seq ?? 0,
  };
  // A gkey sealed before `minter` existed names no minter: the importer
  // reads the sender as the minter then.
  if (inner.minter !== undefined) {
    if (typeof inner.minter !== "string" || inner.minter === "") {
      throw new PayloadError("bad minter");
    }
    parsed.minter = inner.minter;
  }
  if (inner.holderNicks !== undefined) {
    const byNick = inner.holderNicks;
    if (
      typeof byNick !== "object" ||
      byNick === null ||
      Array.isArray(byNick) ||
      !Object.values(byNick).every(
        (dids) => Array.isArray(dids) && dids.every((d) => typeof d === "string" && d !== ""),
      )
    ) {
      throw new PayloadError("bad holderNicks");
    }
    // Read through the nick brand, never by indexing the parsed object:
    // a nick is a peer-chosen string, and `constructor` would resolve
    // to Object.prototype's member on a plain record.
    parsed.holderNicks = nicksFrom(
      Object.entries(byNick as Record<string, string[]>) as [string, string[]][],
    );
  }
  if (inner.sentTo !== undefined) {
    const sentTo = inner.sentTo;
    if (!Array.isArray(sentTo) || !sentTo.every((n) => typeof n === "string" && n !== "")) {
      throw new PayloadError("bad sentTo");
    }
    parsed.sentTo = sentTo as string[];
  }
  return parsed;
}

/**
 * A periodic rotation, carried as a channel message encrypted under the OLD
 * epoch's key: `key` is the NEW epoch's 32-byte key (base64), `sid` the new
 * epoch it opens, `c` the sender's counter under the OLD epoch. The v4
 * envelope around it still names the OLD `sid`: the reader decrypts with
 * the old epoch key, then imports this one.
 */
export type GrotateInner = { t: "grotate"; c: number; sid: string; key: string };

export function parseGrotateInner(inner: Record<string, unknown>): GrotateInner {
  if (inner.t !== "grotate") throw new PayloadError("not a grotate");
  const sid = str(inner, "sid");
  const key = str(inner, "key");
  if (sid === "" || key === "") throw new PayloadError("empty grotate field");
  const c = inner.c;
  if (typeof c !== "number" || !Number.isInteger(c) || c < 0) throw new PayloadError("bad c");
  return { t: "grotate", c, sid, key };
}

/** A channel chat message as epoch plaintext: `c` is the sender's counter in this epoch, the `body` is shown, nothing else. */
export type ChannelTextInner = { t: "text"; c: number; body: string };

export function parseChannelTextInner(inner: Record<string, unknown>): ChannelTextInner {
  if (inner.t !== "text") throw new PayloadError("not a channel text");
  const body = str(inner, "body");
  const c = inner.c;
  if (typeof c !== "number" || !Number.isInteger(c) || c < 0) throw new PayloadError("bad c");
  return { t: "text", c, body };
}

// How many lines a payload takes, counted the way grappa does when it
// fragments (`Grappa.IRC.E2e.fragment/5`): refused past 64 lines (413). cic
// never computes the relayed-line reserve itself (#1108): the caller hands in
// `lineBudget`, the bytes one relayed line leaves for the PRIVMSG body, which
// is the network's published `frame_budget_base` minus the target's UTF-8 byte
// length (`LineSplit.frame_budget/2`). What is left here is the CTCP head.
export const MAX_FRAGMENTS = 64;

function utf8Length(text: string): number {
  return encoder.encode(text).length;
}

/**
 * The lines `payload` (its compact JSON text) takes when sent as `verb` from
 * device `from` to `to` (a did or `*`) with `lineBudget` bytes per line. The
 * same arithmetic as grappa's `E2e.fragment/5`: a line's head
 * (`\x01E2E VERB msgid i/n from to ` and the closing `\x01`) widens with the
 * digits of `n`, so the smallest `n` whose `n` lines of room cover the payload
 * decides the chunk size, and grappa then cuts exactly `n` lines (the room for
 * `n - 1` was too small, and is never smaller than the room for `n`). `Infinity` when no `n` up to `MAX_FRAGMENTS` fits,
 * which grappa refuses.
 */
export function linesNeeded(
  verb: SendVerb,
  payload: string,
  lineBudget: number,
  from: string,
  to: string,
): number {
  const size = utf8Length(payload);
  for (let n = 1; n <= MAX_FRAGMENTS; n++) {
    const head = utf8Length(
      `\x01E2E ${verb.toUpperCase()} ${"x".repeat(11)} ${n}/${n} ${from} ${to} `,
    );
    const room = lineBudget - head - 1;
    if (room > 0 && room * n >= size) return n;
  }
  return Number.POSITIVE_INFINITY;
}
