// issue 2430 — the encrypted queries as the UI sees them: one window per
// (network, peer nick), its rows, and who the nick is pinned to.
//
// The window lives in cic only (2430 comment 6333417572): grappa learns
// nothing about it beyond the E2E lines it already relays, its rows are the
// device's own (`e2e/chatStore.ts`), and so is its unread count. This module
// is the glue between those stores, the E2E client (`e2e/client.ts`) and
// grappa's doors (`api.ts`), and it keeps a reactive copy of what the open
// windows show. IndexedDB stays the truth: every tab drains the same inbox,
// so a tab that changes a chat says so on a BroadcastChannel, and the others
// read it again.
//
// When things happen:
//   * a network shows up in the list after login, and the user topic joins
//     (every reconnect): drain this device's inbox there;
//   * an `e2e_message` arrives: drain that network's (the push only says
//     there is something, and reaches every device of the user; the drain
//     takes what is this device's, in id order, with the rest);
//   * messages wait for keys: a tick every few seconds reports the ones
//     that waited too long;
//   * a drain opened pre-key messages: refill the key bundle;
//   * a SAS is under way: the same tick ends it when its time runs out, or
//     when the page that held its secret went away (`e2e/sas.ts`);
//   * grappa drops a message it had accepted (`e2e_send_dropped`): its row
//     turns failed.
//
// An order challenge is answered inside the drain (`e2e/client.ts`), against
// the device's send log (`e2e/orders.ts`) and the network's 005 `NETWORK=`.
//
// An identity is never replaced silently (`e2e/identity.ts`): when grappa
// holds one this browser cannot speak for, the network reads "elsewhere"
// (`identityElsewhere`, and why: `elsewhereReason`), nothing runs on it, and
// the window offers the two ways out: pairing this browser with a device
// that holds the identity, which it names (`identityDevices`, issue 2547),
// or, confirmed, starting a new one here (`replaceEncryptedIdentity`).

import { createEffect, createSignal, onCleanup } from "solid-js";
import {
  ApiError,
  ackE2eDeviceInbox,
  claimE2eDeviceKeys,
  copyE2e,
  listE2eDeviceInbox,
  listE2eDevices,
  sendE2e,
} from "./api";
import { token } from "./auth";
import { subscribeChannelE2eRows } from "./channelE2eRows";
import { type ChannelKey, channelKey, decodeChannelKey } from "./channelKey";
import { parseE2eTopicTag, topicByChannel } from "./channelTopic";
import { browserE2e } from "./e2e/browser";
import { atNick, type ByNick, nickEntries, nickValues, noNicks } from "./e2e/byNick";
import { type Chat, type ChatRow, isMessage, type SendDropped } from "./e2e/chatStore";
import {
  claimAnswer,
  copyAnswer,
  type Door,
  devicesAnswer,
  type E2eClient,
  type E2eContext,
  e2eClient,
  IdentityElsewhereError,
  NoAccountError,
  type PeerTrust,
  type Report,
  refusedBy,
} from "./e2e/client";
import type { PinOutcome } from "./e2e/engine";
import type { FileInner } from "./e2e/fileInner";
import {
  accountSlot,
  type ElsewhereReason,
  type HeldDevices,
  heldDevices,
  type IdentityState,
  ownDidOf,
  replaceIdentity,
  syncIdentity,
} from "./e2e/identity";
import { type OrderScope, sendLog, subjectKey } from "./e2e/orders";
import type { SasStep, SasView } from "./e2e/sas";
import { fold } from "./e2e/wire";
import { t } from "./i18n";
import { identityScopedStore } from "./identityScopedStore";
import {
  casemappingForNetwork,
  chantypesForNetwork,
  frameBudgetBaseForNetwork,
  isupportForNetwork,
} from "./isupport";
import { membersByChannel, onMembersSeeded, onPresenceDelta } from "./members";
import { networkBySlug, networks, user } from "./networks";
import { encryptedWindowName } from "./windowKinds";
import type { SessionWireE2eDropReason } from "./wireTypes";

/** How often what waits on the clock is checked: messages waiting for keys (a minute), SASes (10). */
export const TICK_MS = 5_000;

/** What the window's trust badge says about the key behind the nick. */
export type Trust = "verified" | "unverified" | "alarm";

/** The rows after which an earlier alarm is answered: the user chose or checked the key. */
const ANSWERS_ALARM = new Set<ChatRow["kind"]>(["pinned", "accepted", "verified"]);

/**
 * The key of the alarm still open: the newest alarm since the user last
 * chose or checked the key (pinned it, took it, verified it by SAS), else
 * null. A new key spoke for the nick and was ignored; issue 2485 makes it a
 * step the chat shows until the user answers it.
 */
export function openAlarm(rows: readonly ChatRow[]): string | null {
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i];
    if (row?.kind === "key_alarm") return row.presented;
    if (row !== undefined && ANSWERS_ALARM.has(row.kind)) break;
  }
  return null;
}

/** Where a message the peer could not read stands (issue 2491): the chat's step card. */
export type UnreadableStep = "unreadable" | "rekey-asked" | "rekey-unanswered";

/**
 * The step a message the peer could not read leaves, read off the newest
 * rows (issue 2491): the last message out failed `unreadable` and nothing was
 * done since ("unreadable"), keys asked for again and still due
 * ("rekey-asked"), or never answered ("rekey-unanswered"); else null. Whatever
 * newer settles it ends it: any other message out, one read from the peer,
 * fresh sessions under the pinned key, a key alarm (a step of its own), a key
 * pinned, taken or verified. A comparison under way and a message that could
 * not be read here say nothing about it.
 */
export function unreadableStep(rows: readonly ChatRow[]): UnreadableStep | null {
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i];
    if (row === undefined) continue;
    switch (row.kind) {
      case "out":
        return row.state === "failed" && row.reason === "unreadable" ? "unreadable" : null;
      case "rekey":
        if (row.phase === "asked") return "rekey-asked";
        return row.phase === "unanswered" ? "rekey-unanswered" : null;
      case "sas_asked":
      case "sas_cancelled":
      case "undecryptable":
        continue;
      case "in":
      case "key_alarm":
      case "pinned":
      case "accepted":
      case "verified":
        return null;
    }
  }
  return null;
}

/**
 * The badge: an open alarm (`openAlarm`) is an alarm. Otherwise the pinned
 * key's own standing. No key yet reads as unverified.
 */
export function trustOf(rows: readonly ChatRow[], peer: PeerTrust | null): Trust {
  if (openAlarm(rows) !== null) return "alarm";
  return peer?.verified === true ? "verified" : "unverified";
}

export type EncryptedChatEntry = { key: string; nick: string; unread: number };

type Ctx = { ctx: E2eContext; bearer: string; slot: string };

/** The `e2e_send_dropped` reasons, as a row's failure. */
const DROPPED: Record<SessionWireE2eDropReason, SendDropped> = {
  late: "late",
  send_failed: "send-failed",
  session_ended: "session-ended",
};

/**
 * grappa's doors for the subject's device `did` on the network: its own
 * inbox, the send door, and the doors to its siblings. A call that fails is
 * answered as its refusal, the cause in the console first (`refusedBy`).
 */
const doors =
  (bearer: string, slug: string) =>
  (did: string): Door => ({
    inbox: async (after) =>
      (await listE2eDeviceInbox(bearer, slug, did, after)).messages.map((m) => ({
        id: m.id,
        from: m.from,
        fromDid: m.from_did,
        verb: m.verb,
        msgid: m.msgid,
        payload: m.payload,
        own: m.own,
        // v63: the folded channel the message was sent to, null for a DM.
        channel: m.channel ?? null,
      })),
    ack: (ids) => ackE2eDeviceInbox(bearer, slug, did, ids),
    claim: (to) => claimAnswer(to, claimE2eDeviceKeys(bearer, slug, to, did)),
    copy: (to, verb, payload) =>
      copyAnswer(to, verb, copyE2e(bearer, slug, to, { from_did: did, verb, payload })),
    devices: () => devicesAnswer(listE2eDevices(bearer, slug)),
    send: async (out) => {
      try {
        return await sendE2e(bearer, slug, {
          target: out.target,
          verb: out.verb,
          from: out.from,
          to: out.to,
          payload: out.payload,
          priority: out.priority,
          expiresAt: out.expiresAt ?? null,
        });
      } catch (err) {
        // The client marks the message failed with the reason.
        return { refused: refusedBy(`the send door refused a ${out.verb} to ${out.target}`, err) };
      }
    },
  });

// The window says it: an identity held elsewhere is where the network stands,
// not a failure to log every time something tries to run on it.
function unlessElsewhere(err: unknown): undefined {
  if (!(err instanceof IdentityElsewhereError)) throw err;
  return undefined;
}

// Where a window is not there to say it (a request, the rail's button), its message is what is shown.
const elsewhereError = (slug: string) =>
  new IdentityElsewhereError(t("encryptedChat.identityElsewhere", { network: slug }));

type Changed = { slug: string; slot: string; chats: string[] };

const exports_ = identityScopedStore((onIdentityChange) => {
  const [chatsBySlug, setChatsBySlug] = createSignal<Record<string, ByNick<Chat>>>({});
  const [rowsByChat, setRowsByChat] = createSignal<Record<string, ChatRow[]>>({});
  const [trustByChat, setTrustByChat] = createSignal<Record<string, PeerTrust | null>>({});
  const [ownKeyBySlug, setOwnKeyBySlug] = createSignal<Record<string, string>>({});
  /** This device's id on each network whose identity is ready here (issue 2454). */
  const [ownDidBySlug, setOwnDidBySlug] = createSignal<Record<string, string>>({});
  const [sasByChat, setSasByChat] = createSignal<Record<string, SasView | null>>({});
  /** Networks whose identity grappa holds and this browser cannot speak for, and why. */
  const [elsewhereBySlug, setElsewhereBySlug] = createSignal<Record<string, ElsewhereReason>>({});
  // issue 2512 — the encrypted window an own send was submitted from, and the
  // one whose chat it then read: what the window's scrollback pane follows and
  // re-latches its unread marker on, as grappa's `ownSendSubmitted` and
  // `lastOwnSend` say for every other window. Events, so a second send from the
  // same window is news too.
  const [encryptedSendSubmitted, setEncryptedSendSubmitted] = createSignal<ChannelKey | null>(
    null,
    { equals: false },
  );
  const [lastEncryptedSend, setLastEncryptedSend] = createSignal<ChannelKey | null>(null, {
    equals: false,
  });
  // issue 2512 — the window of the chat this tab last deleted: the compose
  // store drops what was typed there (`lib/compose.ts`), whichever door
  // deleted it.
  const [encryptedChatDeleted, setEncryptedChatDeleted] = createSignal<ChannelKey | null>(null, {
    equals: false,
  });
  // issue 2513 — the chats this tab shows as the payloads that crossed IRC
  // rather than as their plaintext (the sidebar row's menu). A way of looking,
  // so this tab's memory: off for every chat until asked, and off again when
  // this tab deletes the chat, which starts over.
  const [wireViewByChat, setWireViewByChat] = createSignal<Record<string, true>>({});
  /** Chats a window showed: kept current. Others are read when shown. */
  const loaded = new Set<string>();
  /** Networks with something waiting on the clock: messages waiting for keys, a SAS. */
  const waiting = new Set<string>();
  const draining = new Map<string, Promise<void>>();
  /** Each network's last refresh: the next one starts after it has set its copy. */
  const refreshing = new Map<string, Promise<void>>();
  const drainAgain = new Set<string>();

  onIdentityChange(() => {
    setChatsBySlug({});
    setRowsByChat({});
    setTrustByChat({});
    setOwnKeyBySlug({});
    setOwnDidBySlug({});
    setSasByChat({});
    setElsewhereBySlug({});
    setEncryptedSendSubmitted(null);
    setLastEncryptedSend(null);
    setEncryptedChatDeleted(null);
    setWireViewByChat({});
    loaded.clear();
    waiting.clear();
    drainAgain.clear();
  });

  const chatId = (slug: string, nick: string) => `${slug} ${fold(nick)}`;

  const channel =
    typeof BroadcastChannel === "undefined" ? null : new BroadcastChannel("grappa-e2e-chats");

  /**
   * The nick the topic of `channel` on `slug` names as the holder of its
   * epoch key, or null when the channel's topic carries no tag: what marks
   * a channel as encrypted. Read off the topic store, which the server
   * seeds on JOIN.
   */
  const e2eTagFor = (slug: string, channel: string): string | null =>
    parseE2eTopicTag(topicByChannel()[channelKey(slug, channel)]?.text ?? "");

  function contextFor(slug: string): Ctx {
    const bearer = token();
    const me = user();
    const network = networkBySlug(slug);
    if (!bearer || !me || network === undefined) throw new Error(`no network ${slug} to use`);
    const slot = accountSlot(me, network.id);
    const scope: OrderScope = {
      subject: subjectKey(me),
      slug,
      network: isupportForNetwork(network.id).network,
      casemapping: casemappingForNetwork(network.id),
      chantypes: chantypesForNetwork(network.id),
    };
    return {
      bearer,
      slot,
      ctx: {
        slot,
        ownNick: network.nick,
        frameBudgetBase: frameBudgetBaseForNetwork(network.id),
        door: doors(bearer, slug),
        orders: (chal, challenger, at) => sendLog.confirms(chal, challenger, scope, at),
        // The network this context is on: the channel E2E steps stamp
        // their events with it, so the rows store can scope by it and
        // the held-epoch registry can key by it.
        slug,
        // The roster of a channel, as the members store holds it, or
        // undefined when it holds none: the channel E2E steps use it for
        // the gkey staleness check and the periodic-rotation election.
        channelMembers: (channel) => {
          const list = membersByChannel()[channelKey(slug, channel)];
          return list === undefined ? undefined : list.map((m) => m.nick);
        },
        // The nick the channel's topic names as the holder of its epoch
        // key, or null when it carries no tag: the seed operation stays
        // silent on an untagged channel.
        topicTagFor: (channel) => e2eTagFor(slug, channel),
      },
    };
  }

  /**
   * Where a sync, or an operation, found the network's identity: what the
   * window shows. Ready, this device's id is read again (a sync may have
   * registered it anew); elsewhere, no device here is ours.
   */
  function identitySynced(slug: string, state: IdentityState): void {
    const reason = state === "ready" ? undefined : state.elsewhere;
    setElsewhereBySlug((prev) => {
      if (prev[slug] === reason) return prev;
      const next = { ...prev };
      if (reason === undefined) delete next[slug];
      else next[slug] = reason;
      return next;
    });
    if (reason === undefined) void readOwnDevice(slug);
    else setOwnDid(slug, undefined);
  }

  function setOwnDid(slug: string, did: string | undefined): void {
    setOwnDidBySlug((prev) => {
      if (prev[slug] === did) return prev;
      const next = { ...prev };
      if (did === undefined) delete next[slug];
      else next[slug] = did;
      return next;
    });
  }

  // A look at the record, never an operation: an operation on a slot with no
  // account would sync, and so make an identity. A read that lands after the
  // network went elsewhere keeps none.
  async function readOwnDevice(slug: string): Promise<void> {
    try {
      const { slot } = contextFor(slug);
      const { accounts } = await browserE2e();
      const did = await ownDidOf(accounts, slot);
      if (!identityElsewhere(slug)) setOwnDid(slug, did ?? undefined);
    } catch (err) {
      console.warn(`[e2e] could not read this device's id on ${slug}`, err);
    }
  }

  const identityElsewhere = (slug: string): boolean => elsewhereBySlug()[slug] !== undefined;

  /** Why the network's identity is elsewhere (issue 2547), or null while it is not. */
  const elsewhereReason = (slug: string): ElsewhereReason | null => elsewhereBySlug()[slug] ?? null;

  /** What grappa holds of the network's identity: what a browser holding none of it shows (issue 2547). */
  async function identityDevices(slug: string): Promise<HeldDevices> {
    return heldDevices(contextFor(slug).bearer, slug);
  }

  async function sync(slug: string): Promise<IdentityState> {
    const c = contextFor(slug);
    const { accounts } = await browserE2e();
    const state = await syncIdentity(accounts, c.bearer, c.slot, slug);
    identitySynced(slug, state);
    return state;
  }

  // An operation on the network's identity. A slot without an account is
  // synced first (only the identity sync makes one), then tried again, once.
  // An identity held elsewhere runs nothing, and is not tried again: only the
  // user moves it (pairing, or a new identity). A 404 from this device's
  // doors says grappa holds the device no more (another device replaced the
  // identity, or revoked this one): the sync works out where it stands.
  async function run<T>(slug: string, op: (client: E2eClient, ctx: E2eContext) => Promise<T>) {
    if (identityElsewhere(slug)) throw elsewhereError(slug);
    const c = contextFor(slug);
    const { olm, accounts, chats, sas } = await browserE2e();
    const client = e2eClient(olm, accounts, chats, Date.now, sas);
    try {
      return await op(client, c.ctx);
    } catch (err) {
      // The record holds no identity this device speaks for: no keys here.
      if (err instanceof IdentityElsewhereError) identitySynced(slug, { elsewhere: "no-keys" });
      if (err instanceof ApiError && err.status === 404 && (await sync(slug)) !== "ready") {
        throw elsewhereError(slug);
      }
      if (!(err instanceof NoAccountError)) throw err;
      if ((await sync(slug)) !== "ready") {
        throw elsewhereError(slug);
      }
      return op(client, c.ctx);
    }
  }

  // One refresh at a time per network (issue 2515). Each reads the whole
  // index and sets the network's copy from it, so two that overlap could set
  // in the other order than they read: a refresh that read before a chat was
  // opened would set its copy over the open's, the window just opened would
  // drop out of the list and the selection would move away from it. A cold
  // notification tap opens a chat while the boot drain refreshes. In turn,
  // a refresh reads after every earlier one has set. A failed one does not
  // hold up the next: its caller has the error.
  function refresh(slug: string, touched: readonly string[]): Promise<void> {
    const next = (refreshing.get(slug) ?? Promise.resolve())
      .catch(() => undefined)
      .then(() => refreshNow(slug, touched));
    refreshing.set(slug, next);
    return next;
  }

  // Reads the network's chat index again, and the trust, SAS and rows of
  // the touched chats a window has shown. Identity first: working out a
  // SAS's emoji may end it (a key that makes no secret), and write that down.
  async function refreshNow(slug: string, touched: readonly string[]): Promise<void> {
    const { slot } = contextFor(slug);
    const { chats } = await browserE2e();
    const shown = touched.filter((key) => loaded.has(`${slug} ${key}`));
    const identity =
      shown.length === 0
        ? undefined
        : await run(slug, (client, ctx) => client.identity(ctx, shown)).catch(unlessElsewhere);
    const index = await chats.chats(slot);
    setChatsBySlug((prev) => ({ ...prev, [slug]: index }));
    if (identity === undefined) return;
    const rows = await Promise.all(shown.map((key) => chats.rows(slot, key)));
    const ids = shown.map((key) => `${slug} ${key}`);
    const each =
      <T>(of: (key: string, i: number) => T) =>
      (prev: Record<string, T>) => {
        const next = { ...prev };
        shown.forEach((key, i) => {
          next[ids[i] as string] = of(key, i);
        });
        return next;
      };
    setRowsByChat(each((_key, i) => rows[i] ?? []));
    setOwnKeyBySlug((prev) => ({ ...prev, [slug]: identity.own }));
    setTrustByChat(each((key) => atNick(identity.peers, key) ?? null));
    setSasByChat(each((key) => atNick(identity.sas, key) ?? null));
    // A SAS another tab runs waits on this tab's clock too: that tab may go.
    if (nickValues(identity.sas).some((view) => view !== null)) waiting.add(slug);
  }

  // Tells this browser's other tabs that the network changed: its chats
  // `touched`, or its identity.
  function tellTabs(slug: string, slot: string, touched: readonly string[]): void {
    const message: Changed = { slug, slot, chats: [...touched] };
    channel?.postMessage(message);
  }

  async function changed(slug: string, touched: readonly string[]): Promise<void> {
    await refresh(slug, touched);
    tellTabs(slug, contextFor(slug).slot, touched);
  }

  /**
   * A pairing just made this browser a device of the network's identity
   * (`completeJoin`): the network is ready here, and every other tab of this
   * browser that holds it elsewhere syncs it again.
   */
  function pairedHere(slug: string, slot: string): void {
    identitySynced(slug, "ready");
    tellTabs(slug, slot, []);
  }

  // Pre-key messages spent one-time keys: the sync refills the bundle. A
  // payload refused as from a device grappa does not list: the sync works out
  // where the identity stands. A drain stopped before a copy from a sibling
  // our list is behind: the sync takes the newer list (`drainE2e` drains
  // again).
  async function afterReport(slug: string, report: Report): Promise<void> {
    if (report.waiting) waiting.add(slug);
    else waiting.delete(slug);
    await changed(slug, report.chats);
    if (report.pkmsgs > 0 || report.unknownDevice || report.listBehind) await sync(slug);
  }

  channel?.addEventListener("message", (event: MessageEvent<Changed>) => {
    const { slug, slot, chats } = event.data;
    // Another identity's tab (a different login in the same browser) is not ours.
    if (networkBySlug(slug) === undefined || contextFor(slug).slot !== slot) return;
    void (async () => {
      // That tab may have started a new identity here, or paired this
      // browser: a network this tab holds elsewhere is synced again first.
      if (identityElsewhere(slug)) await sync(slug);
      await refresh(slug, chats);
    })().catch((err: unknown) => {
      console.warn(`[e2e] could not read the chats another tab changed on ${slug}`, err);
    });
  });

  /** Takes what waits in the network's inbox; a drain asked for while one runs runs once more after it. */
  function drainE2e(slug: string): Promise<void> {
    const running = draining.get(slug);
    if (running !== undefined) {
      drainAgain.add(slug);
      return running;
    }
    const drain = (async () => {
      do {
        drainAgain.delete(slug);
        const report = await run(slug, (client, ctx) => client.drain(ctx));
        await afterReport(slug, report);
        // Stopped before a sibling's copy: the sync took our newer list, and
        // the copy, with all past it, is read now.
        if (report.listBehind) drainAgain.add(slug);
      } while (drainAgain.has(slug));
    })()
      .catch(unlessElsewhere)
      .finally(() => draining.delete(slug));
    draining.set(slug, drain);
    return drain;
  }

  function drainEveryNetwork(): void {
    for (const network of networks() ?? []) {
      void drainE2e(network.slug).catch((err: unknown) => {
        console.warn(`[e2e] could not drain the encrypted inbox on ${network.slug}`, err);
      });
    }
  }

  // Each network on its own: one that fails is logged and tried again on the
  // next tick, and never holds up the ones after it.
  async function tickWaiting(): Promise<void> {
    for (const slug of [...waiting]) {
      // A network that left the list (detached) has nothing left to tick here.
      if (networkBySlug(slug) === undefined) {
        waiting.delete(slug);
        continue;
      }
      try {
        await afterReport(slug, await run(slug, (client, ctx) => client.tick(ctx)));
      } catch (err) {
        if (err instanceof IdentityElsewhereError) waiting.delete(slug);
        else console.warn(`[e2e] could not check what waits on ${slug}`, err);
      }
    }
  }

  /** Shows the chat with `nick`: reads its rows and trust, and keeps them current. */
  async function loadEncryptedChat(slug: string, nick: string): Promise<void> {
    loaded.add(chatId(slug, nick));
    await refresh(slug, [fold(nick)]);
  }

  async function openEncryptedChat(slug: string, nick: string): Promise<void> {
    const { chats } = await browserE2e();
    await chats.open(contextFor(slug).slot, nick);
    await changed(slug, [fold(nick)]);
  }

  /**
   * The nick the device's chat index stores for the chat with `nick`, else
   * `nick` (issue 2515). Read off the store, not the page's copy: a door that
   * opens a chat from a nick spelled elsewhere (a notification carries the
   * wire's) keeps the name the chat already has, and on a cold start the
   * page's copy is not in yet.
   */
  async function encryptedChatNick(slug: string, nick: string): Promise<string> {
    const { chats } = await browserE2e();
    return atNick(await chats.chats(contextFor(slug).slot), nick)?.nick ?? nick;
  }

  async function closeEncryptedChat(slug: string, nick: string): Promise<void> {
    const { chats } = await browserE2e();
    await chats.close(contextFor(slug).slot, nick);
    await changed(slug, [fold(nick)]);
  }

  /**
   * Deletes the chat with `nick` on this device, in every tab, and what the
   * engine still holds of it in the clear; the pin and the sessions stay.
   * A later message, or `/equery`, opens it again empty.
   */
  async function deleteEncryptedChat(slug: string, nick: string): Promise<void> {
    await changed(slug, await run(slug, (client, ctx) => client.deleteChat(ctx, nick)));
    setWireView(chatId(slug, nick), false);
    setEncryptedChatDeleted(channelKey(slug, encryptedWindowName(nick)));
  }

  function setWireView(id: string, on: boolean): void {
    setWireViewByChat((prev) => {
      if ((prev[id] === true) === on) return prev;
      const next = { ...prev };
      if (on) next[id] = true;
      else delete next[id];
      return next;
    });
  }

  /** Flips the chat with `nick` between its plaintext and its ciphertext (issue 2513). */
  function toggleEncryptedWireView(slug: string, nick: string): void {
    setWireView(chatId(slug, nick), !encryptedWireView(slug, nick));
  }

  /** Whether this tab shows the chat with `nick` as the payloads that crossed IRC. */
  const encryptedWireView = (slug: string, nick: string): boolean =>
    wireViewByChat()[chatId(slug, nick)] === true;

  /** Whether the chat with `nick` keeps any message on this device: what its close asks about. */
  async function encryptedChatHasMessages(slug: string, nick: string): Promise<boolean> {
    const { chats } = await browserE2e();
    return (await chats.rows(contextFor(slug).slot, nick)).some(isMessage);
  }

  async function readEncryptedChat(slug: string, nick: string): Promise<void> {
    if ((encryptedChat(slug, nick)?.unread ?? 0) === 0) return;
    const { chats } = await browserE2e();
    await chats.read(contextFor(slug).slot, nick);
    await changed(slug, [fold(nick)]);
  }

  // The one door of every own send, to a chat or to a channel: the window it
  // went from is told at Enter and again once it went (issue 2512), and a
  // send to a chat reads the chat, as a send reads any window — what is
  // above it was seen by whoever wrote below it. `readAfter` is null for a
  // channel, whose read state is grappa's cursor, not the chat store's.
  async function sendOwn(
    slug: string,
    windowKey: ChannelKey,
    send: (client: E2eClient, ctx: E2eContext) => Promise<Report>,
    readAfter: (() => Promise<void>) | null,
  ): Promise<void> {
    setEncryptedSendSubmitted(windowKey);
    const report = await run(slug, send);
    await afterReport(slug, report);
    if (readAfter !== null) await readAfter();
    setLastEncryptedSend(windowKey);
  }

  // A text and an attachment to `nick` leave the same rows.
  const sendToChat = (
    slug: string,
    nick: string,
    send: (client: E2eClient, ctx: E2eContext) => Promise<Report>,
  ): Promise<void> =>
    sendOwn(slug, channelKey(slug, encryptedWindowName(nick)), send, () =>
      readEncryptedChat(slug, nick),
    );

  const sendEncrypted = (slug: string, nick: string, body: string): Promise<void> =>
    sendToChat(slug, nick, (client, ctx) => client.send(ctx, nick, body));

  /**
   * Sends the attachment `file` to `nick` (issue 2517): the ciphertext is
   * already on grappa, and this message carries its key, its URL and its
   * metadata.
   */
  const sendEncryptedFile = (slug: string, nick: string, file: FileInner): Promise<void> =>
    sendToChat(slug, nick, (client, ctx) => client.sendFile(ctx, nick, file));

  /** Asks `nick` for its keys again: the user's answer to a message none of its devices could read (issue 2491). */
  async function rekeyEncrypted(slug: string, nick: string): Promise<void> {
    const report = await run(slug, (client, ctx) => client.rekey(ctx, nick));
    await afterReport(slug, report);
  }

  /** Asks `nick` for its keys: the encrypted chat with it was just agreed (issue 2486). */
  async function askEncryptedKeys(slug: string, nick: string): Promise<void> {
    const report = await run(slug, (client, ctx) => client.askKeys(ctx, nick));
    await afterReport(slug, report);
  }

  /**
   * Whether `channel` on `slug` is in encrypted mode: its topic carries
   * an E2E tag, so a row typed there goes out encrypted, never in the
   * clear (compose routes on this). A channel whose topic has no tag is
   * cleartext, whatever the key store holds for it.
   */
  function channelEncrypted(slug: string, channel: string): boolean {
    return e2eTagFor(slug, channel) !== null;
  }

  /**
   * Sends `body` to `channel`, encrypted under the channel's epoch
   * (wire v4): the key is distributed pairwise first when the epoch is
   * new. `members` is the roster the channel window holds, or undefined
   * when it holds none: the row then waits for one. It takes the one
   * own-send door, for the channel's own window (`channelKey(slug,
   * channel)`), the one compose sent it from.
   */
  const sendChannelEncrypted = (
    slug: string,
    channel: string,
    body: string,
    members: string[] | undefined,
  ): Promise<void> =>
    sendOwn(
      slug,
      channelKey(slug, channel),
      (client, ctx) => client.sendChannel(ctx, channel, body, members),
      null,
    );

  /**
   * Broadcasts a key request for `channel` on the channel itself
   * (`client.requestChannelKey`): the ask a newcomer makes when it holds
   * no epoch. The channel UI calls this when it offers an encrypted
   * channel the device has no key for; until then nothing asks here. A
   * network held elsewhere runs nothing, and is not retried.
   */
  async function requestChannelKey(slug: string, channel: string): Promise<void> {
    try {
      const report = await run(slug, (client, ctx) => client.requestChannelKey(ctx, channel));
      await afterReport(slug, report);
    } catch (err) {
      unlessElsewhere(err);
    }
  }

  /**
   * The roster seed for `channel` (`client.seedChannel`): the audit
   * against `members` and, when no epoch is held, the key request — in
   * one operation. The client stays silent on a channel whose topic
   * carries no tag. A network held elsewhere runs nothing, and is not
   * retried: only the user moves it.
   */
  async function seedChannel(slug: string, channel: string, members: string[]): Promise<void> {
    try {
      const report = await run(slug, (client, ctx) => client.seedChannel(ctx, channel, members));
      await afterReport(slug, report);
    } catch (err) {
      unlessElsewhere(err);
    }
  }

  /**
   * A membership delta on `channel` (`members.ts`): `joined` the nick
   * that joined, `left` the nick that left, was kicked, or quit,
   * `members` the roster after the change. Distributes the epoch key on
   * a join, rotates it on a leave, drops the channel on our own leave.
   * A network held elsewhere runs nothing, and is not retried: only the
   * user moves it.
   */
  async function channelMembersChanged(
    slug: string,
    channel: string,
    joined: string | null,
    left: string | null,
    members: string[],
  ): Promise<void> {
    try {
      const report = await run(slug, (client, ctx) =>
        client.channelMembersChanged(ctx, channel, joined, left, members),
      );
      await afterReport(slug, report);
    } catch (err) {
      unlessElsewhere(err);
    }
  }

  /** This device on the network, its did and our master key: what a consent line goes from (issue 2486). */
  function encryptedDevice(slug: string): Promise<{ did: string; master: string }> {
    return run(slug, (client, ctx) => client.device(ctx));
  }

  /** Pins the master `key` to `nick`: `verified` when the user verified it by hand (issue 2544), not when taken off the alarm. */
  async function pinEncryptedKey(
    slug: string,
    nick: string,
    key: string,
    verified: boolean,
  ): Promise<PinOutcome> {
    const { result, ...report } = await run(slug, (client, ctx) =>
      client.pin(ctx, nick, key, verified),
    );
    // A pin asks the nick for its list, which may wait on the clock.
    if (result === "pinned") await afterReport(slug, report);
    return result;
  }

  /**
   * DESTRUCTIVE, and only for the user's confirmed choice: deletes this
   * account's identity for the network on grappa and starts a new one here
   * (`replaceIdentity`). Then the network runs as any other: its inbox is
   * drained, and the windows it shows read the new identity. The flag the
   * choice was made on may be stale (another tab started a new identity, or
   * paired this browser): a sync first, and an identity this browser speaks
   * for after all is kept, never deleted.
   */
  async function replaceEncryptedIdentity(slug: string): Promise<void> {
    if ((await sync(slug)) !== "ready") {
      const c = contextFor(slug);
      const { accounts } = await browserE2e();
      await replaceIdentity(accounts, c.bearer, c.slot, slug);
      identitySynced(slug, "ready");
    }
    const shown = [...loaded].flatMap((id) =>
      id.startsWith(`${slug} `) ? [id.slice(slug.length + 1)] : [],
    );
    await refresh(slug, shown);
    await drainE2e(slug);
  }

  /** The user's step in the emoji comparison with `nick`. */
  async function verifyEncrypted(slug: string, nick: string, step: SasStep): Promise<void> {
    const report = await run(slug, (client, ctx) => client.verify(ctx, nick, step));
    await afterReport(slug, report);
  }

  /** grappa dropped `msgid` after accepting it (`e2e_send_dropped`). */
  async function encryptedSendDropped(
    slug: string,
    msgid: string,
    reason: SessionWireE2eDropReason,
  ): Promise<void> {
    // Every device of the user hears it: on a network held elsewhere it is
    // another device's, and nothing of it is this browser's.
    try {
      const report = await run(slug, (client, ctx) => client.dropped(ctx, msgid, DROPPED[reason]));
      await afterReport(slug, report);
    } catch (err) {
      unlessElsewhere(err);
    }
  }

  /**
   * grappa says `nick` is not on the network (`no_such_nick`, issue 2497):
   * what waits for its keys turns failed now, not after `OUTQ_TTL_MS`. Never
   * gated on `waiting`: the push follows the KEYREQ's 202 by one ircd round
   * trip, while the send that queued the message is still storing it, so the
   * set is not yet written. The account lock (`withEngine`) is what orders
   * the two: this step runs once the send has stored what it queued.
   */
  async function encryptedPeerAbsent(slug: string, nick: string): Promise<void> {
    try {
      const report = await run(slug, (client, ctx) => client.absent(ctx, nick));
      await afterReport(slug, report);
    } catch (err) {
      unlessElsewhere(err);
    }
  }

  /** The open encrypted chats of a network, in the order they were first opened. */
  const encryptedChatsFor = (slug: string): EncryptedChatEntry[] =>
    nickEntries(chatsBySlug()[slug] ?? noNicks<Chat>())
      .filter(([, chat]) => chat.open)
      .map(([key, chat]) => ({ key, nick: chat.nick, unread: chat.unread }));

  const encryptedChat = (slug: string, nick: string): Chat | undefined =>
    atNick(chatsBySlug()[slug] ?? noNicks<Chat>(), nick);

  const encryptedRows = (slug: string, nick: string): ChatRow[] | undefined =>
    rowsByChat()[chatId(slug, nick)];

  const encryptedTrust = (slug: string, nick: string): PeerTrust | null =>
    trustByChat()[chatId(slug, nick)] ?? null;

  const ownKey = (slug: string): string | undefined => ownKeyBySlug()[slug];
  /** This device's id on the network, once a sync found its identity ready here (issue 2454). */
  const ownDevice = (slug: string): string | undefined => ownDidBySlug()[slug];

  // None while the identity is elsewhere: nothing runs on the network, and
  // the window's dialog over the card that leads out of that state would
  // leave it unreachable. A refresh that finds the identity elsewhere stops
  // before the SAS, so the view kept is the one from before: it is back,
  // as it was, when the identity is.
  const encryptedSas = (slug: string, nick: string): SasView | null =>
    identityElsewhere(slug) ? null : (sasByChat()[chatId(slug, nick)] ?? null);

  /**
   * Drains each network's inbox once per login, as the network list brings
   * it (the user topic's join may come before the list does), and ticks
   * waiting messages. Registered by main.tsx.
   */
  function mountEncryptedChats(): void {
    const drained = new Set<string>();
    // `tickWaiting` logs each network's failure itself, and goes on.
    const tick = setInterval(() => void tickWaiting(), TICK_MS);
    onCleanup(() => clearInterval(tick));
    // Channel E2E rows (wire v4): the decrypted channel lines land in
    // the rows store, so a drain that ACKs them does not throw them away.
    // No rendering here: the store only keeps them for the channel UI.
    const unsubscribeRows = subscribeChannelE2eRows();
    onCleanup(() => unsubscribeRows());
    // Channel E2E rotation triggers (wire v4): a member joined or left a
    // channel — the epoch key is distributed, or rotated. The delta's
    // roster is after the change; our own leave drops the channel's keys
    // (`client.channelMembersChanged` judges it off the network's nick).
    // The client gates the rotation on the server's protocol (63): a
    // delta on a server below it rotates nothing. A network held
    // elsewhere runs nothing (`channelMembersChanged` swallows that),
    // and a channel on no network this browser knows is not ours. A
    // channel whose topic carries no tag is cleartext: its joins and
    // parts never open the sealed record at all. An epoch held for a
    // channel that stopped advertising still rotates, via the send-time
    // audit before every send and the periodic rotation.
    const unsubscribePresence = onPresenceDelta((delta) => {
      const decoded = decodeChannelKey(delta.key);
      if (decoded === null || networkBySlug(decoded.slug) === undefined) return;
      if (delta.joined === null && delta.left === null) return;
      if (e2eTagFor(decoded.slug, decoded.name) === null) return;
      void channelMembersChanged(
        decoded.slug,
        decoded.name,
        delta.joined,
        delta.left,
        delta.members,
      ).catch((err: unknown) => {
        console.warn(
          `[e2e] could not handle a membership change on ${decoded.slug} ${decoded.name}`,
          err,
        );
      });
    });
    onCleanup(() => unsubscribePresence());
    // A roster seeded (a NAMES burst after joining, or a join reply):
    // the audit for the channel runs then — a member who left while
    // every cic was closed is caught here, not only on a live leave —
    // and, when no epoch is held, the seed asks for the key. Both ride
    // one operation; a channel whose topic carries no tag stays silent.
    const unsubscribeSeeded = onMembersSeeded((key, members) => {
      const decoded = decodeChannelKey(key);
      if (decoded === null || networkBySlug(decoded.slug) === undefined) return;
      void seedChannel(decoded.slug, decoded.name, members).catch((err: unknown) => {
        console.warn(`[e2e] could not seed the epoch on ${decoded.slug} ${decoded.name}`, err);
      });
    });
    onCleanup(() => unsubscribeSeeded());
    onIdentityChange(() => drained.clear());
    createEffect(() => {
      if (!token() || !user()) return;
      for (const network of networks() ?? []) {
        if (drained.has(network.slug)) continue;
        drained.add(network.slug);
        void drainE2e(network.slug).catch((err: unknown) => {
          drained.delete(network.slug);
          console.warn(`[e2e] could not drain the encrypted inbox on ${network.slug}`, err);
        });
      }
    });
  }

  return {
    drainE2e,
    drainEveryNetwork,
    loadEncryptedChat,
    openEncryptedChat,
    encryptedChatNick,
    closeEncryptedChat,
    deleteEncryptedChat,
    encryptedChatHasMessages,
    readEncryptedChat,
    sendEncrypted,
    sendEncryptedFile,
    sendChannelEncrypted,
    channelEncrypted,
    requestChannelKey,
    seedChannel,
    channelMembersChanged,
    encryptedSendSubmitted,
    lastEncryptedSend,
    encryptedChatDeleted,
    rekeyEncrypted,
    askEncryptedKeys,
    encryptedDevice,
    pinEncryptedKey,
    replaceEncryptedIdentity,
    identitySynced,
    identityElsewhere,
    elsewhereReason,
    identityDevices,
    pairedHere,
    verifyEncrypted,
    encryptedSendDropped,
    encryptedPeerAbsent,
    encryptedChatsFor,
    encryptedChat,
    encryptedRows,
    encryptedTrust,
    encryptedSas,
    encryptedWireView,
    toggleEncryptedWireView,
    ownKey,
    ownDevice,
    mountEncryptedChats,
  };
});

export const drainE2e = exports_.drainE2e;
export const drainEveryNetwork = exports_.drainEveryNetwork;
export const loadEncryptedChat = exports_.loadEncryptedChat;
export const openEncryptedChat = exports_.openEncryptedChat;
export const encryptedChatNick = exports_.encryptedChatNick;
export const closeEncryptedChat = exports_.closeEncryptedChat;
export const deleteEncryptedChat = exports_.deleteEncryptedChat;
export const encryptedChatHasMessages = exports_.encryptedChatHasMessages;
export const readEncryptedChat = exports_.readEncryptedChat;
export const sendEncrypted = exports_.sendEncrypted;
export const sendEncryptedFile = exports_.sendEncryptedFile;
export const sendChannelEncrypted = exports_.sendChannelEncrypted;
export const channelEncrypted = exports_.channelEncrypted;
export const requestChannelKey = exports_.requestChannelKey;
export const seedChannel = exports_.seedChannel;
export const channelMembersChanged = exports_.channelMembersChanged;
export const encryptedSendSubmitted = exports_.encryptedSendSubmitted;
export const lastEncryptedSend = exports_.lastEncryptedSend;
export const encryptedChatDeleted = exports_.encryptedChatDeleted;
export const rekeyEncrypted = exports_.rekeyEncrypted;
export const askEncryptedKeys = exports_.askEncryptedKeys;
export const encryptedDevice = exports_.encryptedDevice;
export const pinEncryptedKey = exports_.pinEncryptedKey;
export const replaceEncryptedIdentity = exports_.replaceEncryptedIdentity;
export const identitySynced = exports_.identitySynced;
export const identityElsewhere = exports_.identityElsewhere;
export const elsewhereReason = exports_.elsewhereReason;
export const identityDevices = exports_.identityDevices;
export const pairedHere = exports_.pairedHere;
export const verifyEncrypted = exports_.verifyEncrypted;
export const encryptedSendDropped = exports_.encryptedSendDropped;
export const encryptedPeerAbsent = exports_.encryptedPeerAbsent;
export const encryptedChatsFor = exports_.encryptedChatsFor;
export const encryptedChat = exports_.encryptedChat;
export const encryptedRows = exports_.encryptedRows;
export const encryptedTrust = exports_.encryptedTrust;
export const encryptedSas = exports_.encryptedSas;
export const encryptedWireView = exports_.encryptedWireView;
export const toggleEncryptedWireView = exports_.toggleEncryptedWireView;
export const ownKey = exports_.ownKey;
export const ownDevice = exports_.ownDevice;
export const mountEncryptedChats = exports_.mountEncryptedChats;
