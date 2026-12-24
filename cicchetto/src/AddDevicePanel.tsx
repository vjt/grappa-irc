import { type Component, createSignal, onCleanup, onMount, Show } from "solid-js";
import AddDeviceOffer from "./AddDeviceOffer";
import { token } from "./lib/auth";
import { pairingDeps } from "./lib/e2e/pairingDeps";
import { type HolderState, holderPairing } from "./lib/e2e/pairingSession";
import { DEVICE_CAP } from "./lib/e2e/wire";
import { errorMessage } from "./lib/friendlyApiError";
import { t } from "./lib/i18n";
import PairResults from "./PairResults";

// issue 2430, X1-crypto — the master's side of a pairing, shown inline in the
// encrypted pane's keys block: the pairing offered to the account's other
// sessions (AddDeviceOffer; issue 2549 took its QR and link away), then the
// two-digit code the new browser shows, TYPED here (the typing is this
// screen's confirmation: someone who joined first has no code to type), then
// what became of each network. All the logic is the session's
// (lib/e2e/pairingSession); this renders its state and forwards the verbs.

type Holder = ReturnType<typeof holderPairing>;

// Why a pairing ended, the one copy of it: the offer component it holds says
// none of its own.
const ENDED: Record<Exclude<HolderState["ended"], "code-mismatch" | null>, string> = {
  closed: t("addDevice.closed"),
  expired: t("addDevice.expired"),
  replaced: t("addDevice.replaced"),
  gone: t("addDevice.gone"),
  "nothing-to-offer": t("addDevice.nothingToOffer"),
  failed: t("addDevice.failed"),
};

// An ended stage always says why; a null would be the session's bug, shown as a failure.
const endedCopy = (ended: HolderState["ended"]): string =>
  ended === null || ended === "code-mismatch" ? ENDED.failed : ENDED[ended];

const TWO_DIGITS = /^\d{2}$/;

const AddDevicePanel: Component<{ onClose: () => void }> = (props) => {
  const [session, setSession] = createSignal<Holder | null>(null);
  const [failed, setFailed] = createSignal<string | null>(null);
  const [typed, setTyped] = createSignal("");
  let gone = false;
  let made: Holder | null = null;

  onMount(async () => {
    const bearer = token();
    if (bearer === null) {
      setFailed(t("addDevice.logFirst"));
      return;
    }
    try {
      const deps = await pairingDeps(bearer);
      // Left the screen while the deps were loading: nothing was started.
      if (gone) return;
      made = holderPairing(deps);
      setSession(made);
    } catch (err) {
      console.warn("[e2e] could not prepare this browser for pairing", err);
      setFailed(t("addDevice.couldNotPrepare", { reason: errorMessage(err) }));
    }
  });

  onCleanup(() => {
    gone = true;
    made?.cancel();
  });

  const state = () => session()?.state();
  const code = () => typed().trim();
  const submit = (event: SubmitEvent) => {
    event.preventDefault();
    if (TWO_DIGITS.test(code())) session()?.submitCode(code());
  };

  const results = (s: HolderState) => (
    <>
      <PairResults results={s.results} />
      <Show when={s.full.length > 0}>
        <p class="muted" data-testid="pair-full">
          {t("addDevice.notOfferedAlready", { max: DEVICE_CAP, networks: s.full.join(", ") })}
        </p>
      </Show>
      <Show when={s.notMaster.length > 0}>
        <p class="muted" data-testid="pair-not-master">
          {t("addDevice.notAddedBrowser", { networks: s.notMaster.join(", ") })}
        </p>
      </Show>
    </>
  );

  return (
    <section class="add-device-panel" data-testid="add-device-panel">
      <Show when={failed()}>
        {(message) => (
          <p role="alert" data-testid="pair-failed">
            {message()}
          </p>
        )}
      </Show>
      <Show when={session()}>
        {(holder) => (
          <>
            {/* Kept mounted while the pairing lives: leaving the screen closes its channel. */}
            <div data-testid="offer-slot" hidden={state()?.stage !== "waiting"}>
              <AddDeviceOffer
                curve={holder().curve}
                onChannel={(channel) => holder().attach(channel)}
                onMessage={(payload) => holder().onPayload(payload)}
                onClosed={(reason) => holder().onClosed(reason)}
              />
            </div>
            <Show when={state()?.stage === "code"}>
              <form class="pair-code" onSubmit={submit}>
                <label>
                  {t("addDevice.typeCodeShown")}
                  <input
                    type="text"
                    class="pair-code-input"
                    data-testid="pair-code-input"
                    inputmode="numeric"
                    maxlength={2}
                    autocomplete="off"
                    value={typed()}
                    onInput={(event) => setTyped(event.currentTarget.value)}
                  />
                </label>
                <button
                  type="submit"
                  data-testid="pair-code-submit"
                  disabled={!TWO_DIGITS.test(code())}
                >
                  {t("addDevice.continue")}
                </button>
              </form>
            </Show>
            <Show when={state()?.stage === "offered"}>
              <p>{t("addDevice.waitingNewBrowser")}</p>
            </Show>
            <Show when={state()?.stage === "signing"}>
              <p>{t("addDevice.addingNewDevice")}</p>
            </Show>
            <Show when={state()?.stage === "done" ? state() : undefined}>
              {(s) => (
                <>
                  {results(s())}
                  <Show when={s().ended !== null}>
                    <p data-testid="pair-unconfirmed">{t("addDevice.newBrowserDid")}</p>
                  </Show>
                </>
              )}
            </Show>
            <Show when={state()?.stage === "ended" ? state() : undefined}>
              {(s) => (
                <>
                  <Show
                    when={s().ended !== "code-mismatch"}
                    fallback={<p data-testid="code-mismatch">{t("addDevice.codesDidNot")}</p>}
                  >
                    <p data-testid="pair-ended">{endedCopy(s().ended)}</p>
                  </Show>
                  {results(s())}
                </>
              )}
            </Show>
          </>
        )}
      </Show>
      <button type="button" data-testid="add-device-close" onClick={() => props.onClose()}>
        {t("addDevice.close")}
      </button>
    </section>
  );
};

export default AddDevicePanel;
