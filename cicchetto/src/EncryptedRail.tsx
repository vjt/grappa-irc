import { type Component, createResource, createSignal, For, Show } from "solid-js";
import AddDevicePanel from "./AddDevicePanel";
import E2eCopyButton from "./E2eCopyButton";
import { atKey, keysOf } from "./lib/byKey";
import { isChannelName } from "./lib/chantypes";
import { requestConfirm } from "./lib/confirmDialog";
import { formatDateTime } from "./lib/dateFormat";
import type { ChatRow, CheckFailure, IdentityCheck } from "./lib/e2e/chatStore";
import type { PinOutcome } from "./lib/e2e/engine";
import type { OwnDevice, RevokeOutcome } from "./lib/e2e/identity";
import { SENT_WINDOW_MS } from "./lib/e2e/orders";
import { holdsMasterHere, ownDevicesHere, revokeDeviceHere } from "./lib/e2e/pairingDeps";
import type { SasCancelReason } from "./lib/e2e/sas";
import { DEVICE_CAP } from "./lib/e2e/wire";
import {
  encryptedChat,
  encryptedRows,
  encryptedSas,
  encryptedTrust,
  identityElsewhere,
  openAlarm,
  ownKey,
  pinEncryptedKey,
  type Trust,
  trustOf,
} from "./lib/encryptedChats";
import { errorMessage } from "./lib/friendlyApiError";
import { rich, t } from "./lib/i18n";
import { chantypesForNetwork } from "./lib/isupport";
import { networkBySlug } from "./lib/networks";

// issue 2485 — the technical half of an encrypted query, in the right rail:
// everything about keys that the chat window and its top bar no longer show
// (vjt: "right rail = everything technical"). Laid out like a settings page,
// one section per subject and a label over each value, the stacked `<dl>`
// every rail card uses (#857):
//   * the peer: the key their nick is pinned to, how far it is trusted, how
//     many of its devices, how the last emoji comparison ended, the last
//     identity check a bot made; and the key actions: verify the key shown,
//     take the key an alarm showed;
//   * this browser's identity: our own key, to copy for a bot's operator, the
//     identity's devices, and the doors to add one and revoke one (only from
//     the browser that holds the master; issue 2544 for the list and the
//     revoke).
//
// What the rail does NOT hold, by vjt's rulings on this issue: the emoji
// comparison itself (it runs in the chat window, modal-like), search and
// "delete this chat" (the top bar's magnifier and shredder), and the two ways
// out of an identity held elsewhere (a card in the chat). While the identity
// is elsewhere, nothing here can act: no key could be pinned or verified.
//
// issue 2507 (vjt's rulings): the comparison starts from a tap on the top
// bar's trust badge, so the rail no longer offers it; and our own key, to
// copy for a bot's operator, lives HERE ONLY. The chat's step cards say what
// to do in words and hold no key to copy.
//
// issue 2544 (vjt's rulings): the key shown is verified with a button beside
// it, for when the user compared it with the peer out of band, a bot's
// printed key included; the form that pinned a pasted key is gone. Either the
// key shown is the peer's, or someone is in the middle and the chat must be
// closed: pasting the "right" key over a different one fixes neither.
//
// Mounted by RailContext, keyed on the window. Issue 2499: it mounts inside
// the query context, as an addition to the query rail and not a replacement
// for it: under the context's heading, which names the conversation (so none
// here), and above the peer's WHOIS card.

type Props = { networkSlug: string; nick: string };

export const TRUST_LABEL: Record<Trust, string> = {
  verified: t("encryptedRail.verified"),
  unverified: t("encryptedRail.unverified"),
  alarm: t("encryptedRail.alarm"),
};

const PIN_REFUSED: Record<Exclude<PinOutcome, "pinned">, string> = {
  "bad-key": t("encryptedRail.bad"),
  "own-key": t("encryptedRail.own"),
};

// Read by the reason a peer sent, its own string, so a `ByKey` (issue 2453).
const SAS_REASON = keysOf<string>({
  user: t("encryptedRail.user"),
  mismatch: t("encryptedRail.mismatch"),
  timeout: t("encryptedRail.timeout"),
  "unexpected-message": t("encryptedRail.unexpected"),
  "commitment-mismatch": t("encryptedRail.commitmentMismatch"),
  "mac-mismatch": t("encryptedRail.macMismatch"),
  "key-changed": t("encryptedRail.changed"),
  "page-gone": t("encryptedRail.pageGone"),
  "bad-key": t("encryptedRail.badA"),
  "other-device": t("encryptedRail.otherDevice"),
} satisfies Record<SasCancelReason, string>);

// A reason that is not one of ours is the peer's own words: quoted, so
// that it does not read as cic's.
const reasonText = (reason: string): string => atKey(SAS_REASON, reason) ?? `"${reason}"`;

/**
 * How the last emoji comparison of the key now pinned ended, from the rows
 * that record it; null when none did. A key chosen since (pinned, or taken
 * off an alarm) ends the search: what came before was about the old one.
 */
export function lastComparison(rows: readonly ChatRow[]): string | null {
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i];
    if (row?.kind === "pinned" || row?.kind === "accepted") return null;
    if (row?.kind === "verified") return t("encryptedRail.matched");
    if (row?.kind === "sas_cancelled") {
      // Another device of ours answered it: nobody stopped it, them least of all.
      if (row.reason === "other-device") return reasonText(row.reason);
      const who = row.by === "you" ? t("encryptedRail.stopped") : t("encryptedRail.stoppedThem");
      return t("format.colon", { what: who, detail: reasonText(row.reason) });
    }
  }
  return null;
}

/** Why a check failed: what was seen, not a guess at intent. The console prints the code. */
export const CHECK_REASON: Record<CheckFailure, string> = {
  "unnamed-network": t("orders.unnamedNetwork"),
  "other-network": t("orders.otherNetwork"),
  expired: t("orders.expired"),
  "pm-to-another": t("orders.pmToAnother"),
  "not-sent": t("orders.notSent", { n: `${SENT_WINDOW_MS / 1000}` }),
  unverified: t("encryptedRail.unverifiedTheir"),
};

/**
 * How a check reads: passed, failed, or not answered HERE. A bot encrypts its
 * challenge to every device of the account and the send log is the device's
 * (#2430w2c), so a line typed on a sibling device reads `not-sent` here, every
 * time, and this device cannot tell it from a line someone else put out in
 * the user's nick: no red alarm over it (DESIGN_NOTES #2485).
 */
export type CheckLook = "passed" | "unanswered" | "failed";

export const checkLook = (check: IdentityCheck): CheckLook =>
  check.passed ? "passed" : check.reason === "not-sent" ? "unanswered" : "failed";

export const CHECK_LOOK: Record<CheckLook, { glyph: string; label: string }> = {
  passed: { glyph: "✓", label: t("encryptedRail.passed") },
  unanswered: { glyph: "–", label: t("encryptedRail.unanswered") },
  failed: { glyph: "✗", label: t("encryptedRail.failed") },
};

const devicesText = (n: number): string => t("encryptedRail.devices", { n: `${n}` });

/** Where a challenged line was said: a channel, or a private message to the bot. */
export function checkPlace(check: IdentityCheck, slug: string): string {
  const network = networkBySlug(slug);
  const chantypes = network === undefined ? ["#", "&"] : chantypesForNetwork(network.id);
  return isChannelName(check.channel, chantypes)
    ? t("encryptedRail.on", { channel: check.channel, network: check.network })
    : t("encryptedRail.privateMessage", { network: check.network });
}

/** How a check ended, when, and where; the reason of a failed one comes after it. */
const CheckLine: Component<{ check: IdentityCheck; slug: string }> = (props) => (
  <>
    <span class={`e2e-check-${checkLook(props.check)}`}>
      {CHECK_LOOK[checkLook(props.check)].label}
    </span>
    {`, ${formatDateTime(props.check.at)}, ${checkPlace(props.check, props.slug)}`}
  </>
);

/**
 * issue 2544 — verifies `peerKey`, the key the peer's nick is pinned to and
 * the one shown beside the button: the user compared it with the peer out of
 * band. Pinning that very key again, verified, is the whole act
 * (`Engine.pin`): the pin stays where it is, the SAS under way on it too, and
 * the badge reads verified. The rail's and the badge's door are this one
 * button; a failure says so under it. The pin takes a round trip, and the
 * button may be gone when it lands: the refresh the pin sets off can read the
 * key verified first, which takes the button away. `onVerified` is called
 * all the same; whether it still has anything to do is its owner's call.
 */
export const VerifyKeyButton: Component<{
  networkSlug: string;
  nick: string;
  peerKey: string;
  testId: string;
  onVerified: (() => void) | null;
}> = (props) => {
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);
  const verify = async () => {
    setBusy(true);
    setError(null);
    let result: PinOutcome;
    try {
      result = await pinEncryptedKey(props.networkSlug, props.nick, props.peerKey, true);
    } catch (err) {
      console.warn(`[e2e] could not verify the key of ${props.nick}`, err);
      setError(t("encryptedRail.couldNotVerify", { reason: errorMessage(err) }));
      return;
    } finally {
      setBusy(false);
    }
    if (result === "pinned") props.onVerified?.();
    else setError(t("encryptedRail.couldNotVerifyKey", { reason: PIN_REFUSED[result] }));
  };
  return (
    <>
      <button
        type="button"
        class="e2e-sas-button"
        data-testid={props.testId}
        disabled={busy()}
        onClick={() => void verify()}
      >
        {t("encryptedRail.verify")}
      </button>
      <Show when={error()}>
        {(message) => (
          <div class="e2e-error" data-testid={`${props.testId}-error`}>
            {message()}
          </div>
        )}
      </Show>
    </>
  );
};

const REVOKE_REFUSED: Record<Exclude<RevokeOutcome, "revoked">, string> = {
  failed: t("encryptedRail.failedThis"),
  unlisted: t("encryptedRail.unlisted"),
  "list-changed": t("encryptedRail.listChanged"),
};

/**
 * issue 2544 (vjt's ruling) — the identity's devices on the network: the id
 * grappa routes each by (a device has no name), when grappa added it, and
 * which one is this browser. From the browser that holds the master each
 * other one has a revoke, behind a confirmation that says what it does: the
 * master signs the list without it, and grappa drops it. Elsewhere the list
 * is read-only (the add-device row's hint says where devices are managed).
 * At the cap (`DEVICE_CAP`, issue 2576) the master's browser is told that
 * adding a device means revoking one first: the pairing would offer this
 * network nothing. Read again when the key shown changes, after a revoke, and when `reload`
 * moves (the add-device panel closed: a device may have joined). A revoke's
 * refusal shows once the read after it is done, and goes with the next read.
 */
const OwnDevices: Component<{ networkSlug: string; master: boolean; reload: number }> = (props) => {
  const [loadError, setLoadError] = createSignal<string | null>(null);
  const [revokeError, setRevokeError] = createSignal<string | null>(null);
  const [revoking, setRevoking] = createSignal(false);
  const [devices, { refetch }] = createResource(
    // One string, which Solid compares by value: `ownKey` wakes its readers
    // on every refresh of any network (encryptedChats writes its whole record
    // again), and a tuple, new each time, would read the list again each time.
    () => {
      const key = ownKey(props.networkSlug);
      return key === undefined ? false : `${props.networkSlug}\n${key}\n${props.reload}`;
    },
    async () => {
      const slug = props.networkSlug;
      setLoadError(null);
      setRevokeError(null);
      try {
        return await ownDevicesHere(slug);
      } catch (err) {
        console.warn(`[e2e] could not list the devices of ${slug}`, err);
        setLoadError(t("encryptedRail.couldNotList", { reason: errorMessage(err) }));
        return null;
      }
    },
  );

  const revoke = async (device: OwnDevice) => {
    setRevoking(true);
    let refused: string | null = null;
    try {
      const result = await revokeDeviceHere(props.networkSlug, device.ed25519);
      if (result !== "revoked") refused = REVOKE_REFUSED[result];
    } catch (err) {
      console.warn(`[e2e] could not revoke the device ${device.did} on ${props.networkSlug}`, err);
      refused = errorMessage(err);
    }
    // The read clears what a revoke said: say it once the read is done.
    await refetch();
    if (refused !== null)
      setRevokeError(t("encryptedRail.couldNotRevoke", { device: device.did, reason: refused }));
    setRevoking(false);
  };

  const confirmRevoke = (device: OwnDevice) =>
    requestConfirm({
      title: t("encryptedRail.revokeDevice"),
      body: t("encryptedRail.revokeDeviceEncryption", { device: device.did }),
      confirmLabel: t("encryptedRail.revoke"),
      onConfirm: () => void revoke(device),
      alternative: null,
      attachments: null,
      choice: null,
      toggle: null,
      defaultButton: "cancel",
    });

  return (
    <>
      <Show when={devices()}>
        {(list) => (
          <dl class="rail-e2e-fields">
            <dt>{t("encryptedRail.devices2")}</dt>
            <dd>
              <ul class="rail-e2e-devices" data-testid="e2e-own-devices">
                <For each={list()}>
                  {(device) => (
                    <li
                      class="rail-e2e-device"
                      data-testid="e2e-own-device"
                      data-did={device.did}
                      data-here={device.here ? "true" : "false"}
                    >
                      <span>
                        <code>{device.did}</code>
                        <Show when={device.here}>
                          <span class="muted"> {t("encryptedRail.browser")}</span>
                        </Show>
                      </span>
                      <Show when={device.addedAt}>
                        {(at) => (
                          <span class="muted">
                            {t("encryptedRail.added", { time: formatDateTime(Date.parse(at())) })}
                          </span>
                        )}
                      </Show>
                      <Show when={props.master && !device.here}>
                        <button
                          type="button"
                          class="e2e-sas-button"
                          data-testid="e2e-own-device-revoke"
                          aria-label={t("encryptedRail.revokeDeviceAria", { device: device.did })}
                          disabled={revoking()}
                          onClick={() => confirmRevoke(device)}
                        >
                          {t("encryptedRail.revoke2")}
                        </button>
                      </Show>
                    </li>
                  )}
                </For>
              </ul>
            </dd>
          </dl>
        )}
      </Show>
      <Show when={props.master && (devices()?.length ?? 0) >= DEVICE_CAP}>
        <p class="muted rail-e2e-hint" data-testid="e2e-own-devices-full">
          {t("encryptedRail.identityHoldsMost", { max: `${DEVICE_CAP}` })}
        </p>
      </Show>
      <Show when={loadError() ?? revokeError()}>
        {(message) => (
          <div class="e2e-error" data-testid="e2e-own-devices-error">
            {message()}
          </div>
        )}
      </Show>
    </>
  );
};

/** Takes the key an alarm showed for the nick: written to now, not verified. */
export function acceptAlarmKey(slug: string, nick: string, key: string): void {
  void pinEncryptedKey(slug, nick, key, false).catch((err: unknown) => {
    console.warn(`[e2e] could not take the new key of ${nick}`, err);
  });
}

const EncryptedRail: Component<Props> = (props) => {
  const [adding, setAdding] = createSignal(false);
  // Moves each time the add-device panel closes: the device list reads again.
  const [panelsClosed, setPanelsClosed] = createSignal(0);
  const closePanel = () => {
    setAdding(false);
    setPanelsClosed((n) => n + 1);
  };
  // Whether this browser holds the master: only it may add a device. Asked
  // again when the key shown changes (a new identity, or a pairing, lands).
  // Unknown (still asking, or no key yet: the sync that makes it is what
  // settles whether this browser holds a master) offers neither the button
  // nor the hint, so a real master never sees the hint first.
  const [master] = createResource(
    // One string, as `OwnDevices` sources its list: compared by value.
    () => {
      const key = ownKey(props.networkSlug);
      return key === undefined ? false : `${props.networkSlug}\n${key}`;
    },
    () => {
      const slug = props.networkSlug;
      return holdsMasterHere(slug).catch((err: unknown) => {
        console.warn(`[e2e] could not tell whether this browser holds the master of ${slug}`, err);
        return false;
      });
    },
  );
  const answered = () => (ownKey(props.networkSlug) === undefined ? undefined : master());

  const display = () => encryptedChat(props.networkSlug, props.nick)?.nick ?? props.nick;
  const rows = () => encryptedRows(props.networkSlug, props.nick) ?? [];
  const peerTrust = () => encryptedTrust(props.networkSlug, props.nick);
  const trust = () => trustOf(rows(), peerTrust());
  const alarm = () => openAlarm(rows());
  const comparison = () => lastComparison(rows());
  const check = () => encryptedChat(props.networkSlug, props.nick)?.check;
  const elsewhere = () => identityElsewhere(props.networkSlug);
  // The key to verify, where the badge's door offers it: a key pinned, not
  // verified, no alarm open (that is answered first: take the new key, or
  // delete the chat), and no emoji comparison running (it ends first).
  const unverifiedKey = () => {
    const peer = peerTrust();
    if (peer === null || trust() !== "unverified") return null;
    return encryptedSas(props.networkSlug, props.nick) === null ? peer.master : null;
  };

  return (
    <div class="rail-e2e selectable-text" data-testid="e2e-rail">
      <section class="rail-e2e-section" data-testid="e2e-rail-peer">
        <h4 class="rail-e2e-section-heading">{display()}</h4>
        <dl class="rail-e2e-fields">
          <dt>{t("encryptedRail.key")}</dt>
          <dd>
            <code class="e2e-key" data-testid="e2e-peer-key">
              {peerTrust()?.master ?? t("encryptedRail.noneYet")}
            </code>
          </dd>
          <dt>{t("encryptedRail.status")}</dt>
          <dd>
            <span
              class={`e2e-trust e2e-trust-${trust()}`}
              data-testid="e2e-rail-trust"
              data-trust={trust()}
            >
              {TRUST_LABEL[trust()]}
            </span>
          </dd>
          <Show when={alarm()}>
            {(key) => (
              <>
                <dt>{t("encryptedRail.ignoredKey")}</dt>
                <dd>
                  <code class="e2e-key e2e-key-alarm" data-testid="e2e-rail-alarm-key">
                    {key()}
                  </code>
                </dd>
              </>
            )}
          </Show>
          <Show when={peerTrust()}>
            {(peer) => (
              <>
                <dt>{t("encryptedRail.devices2")}</dt>
                <dd data-testid="e2e-peer-devices">{devicesText(peer().devices)}</dd>
              </>
            )}
          </Show>
          <Show when={comparison()}>
            {(text) => (
              <>
                <dt>{t("encryptedRail.lastEmojiComparison")}</dt>
                <dd data-testid="e2e-rail-comparison">{text()}</dd>
              </>
            )}
          </Show>
          <Show when={check()}>
            {(c) => (
              <>
                <dt>{t("encryptedRail.lastIdentityCheck")}</dt>
                <dd
                  data-testid="e2e-identity-check"
                  data-passed={c().passed ? "true" : "false"}
                  data-reason={c().reason ?? ""}
                >
                  <Show
                    when={c().reason}
                    fallback={<CheckLine check={c()} slug={props.networkSlug} />}
                  >
                    {(reason) =>
                      rich("format.colon", {
                        what: <CheckLine check={c()} slug={props.networkSlug} />,
                        detail: <span class="muted">{CHECK_REASON[reason()]}</span>,
                      })
                    }
                  </Show>
                </dd>
              </>
            )}
          </Show>
        </dl>
        <Show when={!elsewhere()}>
          <Show when={unverifiedKey()}>
            {(key) => (
              <VerifyKeyButton
                networkSlug={props.networkSlug}
                nick={props.nick}
                peerKey={key()}
                testId="e2e-peer-verify"
                onVerified={null}
              />
            )}
          </Show>
          <Show when={alarm()}>
            {(key) => (
              <button
                type="button"
                class="e2e-sas-button"
                data-testid="e2e-rail-alarm-accept"
                onClick={() => acceptAlarmKey(props.networkSlug, props.nick, key())}
              >
                {t("encryptedRail.takeIgnoredKey")}
              </button>
            )}
          </Show>
        </Show>
      </section>
      <section class="rail-e2e-section" data-testid="e2e-rail-own">
        <h4 class="rail-e2e-section-heading">{t("encryptedRail.identity")}</h4>
        <Show
          when={!elsewhere()}
          fallback={
            <p class="muted rail-e2e-hint" data-testid="e2e-rail-elsewhere">
              {t("encryptedRail.heldAnotherDevice")}
            </p>
          }
        >
          <dl class="rail-e2e-fields">
            <dt>{t("encryptedRail.key2")}</dt>
            <dd>
              <code class="e2e-key" data-testid="e2e-own-identity">
                {ownKey(props.networkSlug) ?? "…"}
              </code>
            </dd>
          </dl>
          <E2eCopyButton
            text={ownKey(props.networkSlug)}
            label={t("encryptedRail.copyKey")}
            testId="e2e-own-identity-copy"
          />
          <OwnDevices
            networkSlug={props.networkSlug}
            master={answered() === true}
            reload={panelsClosed()}
          />
          <Show when={answered() === true}>
            <Show when={!adding()} fallback={<AddDevicePanel onClose={closePanel} />}>
              <button
                type="button"
                class="e2e-copy"
                data-testid="e2e-add-device"
                onClick={() => setAdding(true)}
              >
                {t("encryptedRail.addDevice")}
              </button>
            </Show>
          </Show>
          <Show when={answered() === false}>
            <p class="muted rail-e2e-hint" data-testid="e2e-add-device-hint">
              {t("encryptedRail.devicesAddedRevoked")}
            </p>
          </Show>
        </Show>
      </section>
    </div>
  );
};

export default EncryptedRail;
