import { useNavigate } from "@solidjs/router";
import { type Component, createSignal, For, onCleanup, onMount, Show } from "solid-js";
import { ApiError } from "./lib/api";
import { token } from "./lib/auth";
import { joinPairing, openChannel, type PairingChannel } from "./lib/e2e/pairing";
import { pairingDeps } from "./lib/e2e/pairingDeps";
import { takeAcceptedPairing } from "./lib/e2e/pairingOffer";
import { type JoinerState, joinerPairing, type NetworkResult } from "./lib/e2e/pairingSession";
import { DEVICE_CAP } from "./lib/e2e/wire";
import { pairedHere } from "./lib/encryptedChats";
import { friendlyApiError } from "./lib/friendlyApiError";
import { t } from "./lib/i18n";
import PairResults from "./PairResults";

// issue 2430, X1 — the `/pair` route, where a browser joins a pairing that
// another device of this account opened ("add a device", AddDeviceOffer).
// Issue 2549: it joins only the offer the "Pair this browser" banner handed
// it (`takeAcceptedPairing`, once, in this tab), and nothing in the address
// bar names one. A link or QR carrying the code opened in the system browser
// rather than the installed app, and paired the wrong one. A Back to this
// route, a reload of it, an old link to it, or a browser with no login finds
// nothing handed over and is told where pairing starts instead.
//
// Outside the Shell, so outside its banners, and an installed app has no
// address bar: every page that ends here offers the way back.
//
// This route joins the rendezvous and holds its channel, and a joiner session
// (lib/e2e/pairingSession) drives it: it reads what arrives, shows the check
// code to type on the other device, and on "Pair this browser" registers this
// browser with each network offered. The route renders the session's state.

type Joined = ReturnType<typeof joinerPairing>;

type Stage =
  | { tag: "none" }
  | { tag: "joining" }
  | { tag: "joined" }
  | { tag: "failed"; message: string };

const ENDED: Record<NonNullable<JoinerState["ended"]>, string> = {
  closed: t("pairJoin.closed"),
  expired: t("pairJoin.expired"),
  replaced: t("pairJoin.replaced"),
  gone: t("pairJoin.gone"),
  "nothing-to-pair": t("pairJoin.nothingToPair"),
  failed: t("pairJoin.failed"),
};

const failure = (err: unknown): string =>
  err instanceof ApiError ? friendlyApiError(err) : t("pairJoin.couldNotReach");

// This browser is paired where it was added now or already was.
const pairedOn = (r: NetworkResult): boolean => r.outcome === "added" || r.outcome === "paired";

const PairJoin: Component = () => {
  const navigate = useNavigate();
  const [stage, setStage] = createSignal<Stage>({ tag: "joining" });
  const [session, setSession] = createSignal<Joined | null>(null);
  let channel: PairingChannel | null = null;
  let gone = false;

  onMount(async () => {
    // Taken first, login or not, so a hand-over never outlives this page.
    const code = takeAcceptedPairing();
    const bearer = token();
    if (code === null || bearer === null) {
      setStage({ tag: "none" });
      return;
    }
    let deps: Awaited<ReturnType<typeof pairingDeps>>;
    try {
      deps = await pairingDeps(bearer);
    } catch (err) {
      console.warn("[e2e] could not prepare this browser for pairing", err);
      setStage({ tag: "failed", message: t("pairJoin.couldNotPrepare") });
      return;
    }
    // Left the route while this browser was being prepared: joining now would
    // take the rendezvous's one joiner slot for a page nobody is on.
    if (gone) return;
    try {
      const rendezvous = await joinPairing(bearer, code.id);
      const joined = joinerPairing({ ...deps, paired: pairedHere }, code);
      channel = openChannel(bearer, rendezvous, {
        onMessage: (payload) => joined.onPayload(payload),
        onClosed: (reason) => joined.onClosed(reason),
      });
      // Left the route while the join was in flight: the cleanup found no
      // channel, so close it here, or the other device waits out the TTL.
      if (gone) {
        joined.cancel();
        void channel.close();
        return;
      }
      joined.attach(channel);
      setSession(joined);
      setStage({ tag: "joined" });
    } catch (err) {
      setStage({ tag: "failed", message: failure(err) });
    }
  });

  onCleanup(() => {
    gone = true;
    session()?.cancel();
    void channel?.close();
  });

  // Nothing more will happen on this page: it says why, and leads back.
  const finished = (): boolean => {
    const tag = stage().tag;
    const joined = session()?.state().stage;
    return tag === "none" || tag === "failed" || joined === "done" || joined === "ended";
  };

  const cancel = async () => {
    session()?.cancel();
    await channel?.close();
    navigate("/", { replace: true });
  };

  return (
    <main class="pair-join">
      <h1>{t("pairJoin.pairDevice")}</h1>
      <Show when={stage().tag === "none"}>
        <p data-testid="pair-none">{t("pairJoin.noPairingJoin")}</p>
      </Show>
      <Show when={stage().tag === "joining"}>
        <p>{t("pairJoin.connectingOtherDevice")}</p>
      </Show>
      <Show when={session()}>
        {(joined) => {
          const j = () => joined().state();
          const full = () => (
            <Show when={j().full.length > 0}>
              <p class="muted" data-testid="pair-full">
                {t("pairJoin.notOfferedAlready", {
                  max: DEVICE_CAP,
                  networks: j().full.join(", "),
                })}
              </p>
            </Show>
          );
          return (
            <>
              <Show when={j().stage === "joining"}>
                <p data-testid="pair-joined">{t("pairJoin.connectedOtherDevice")}</p>
              </Show>
              <Show when={j().stage === "code"}>
                <p class="pair-code" data-testid="pair-check-code">
                  {t("pairJoin.typeCodeOther", { code: j().checkCode ?? "" })}
                </p>
              </Show>
              <Show when={j().stage === "confirm"}>
                <p>{t("pairJoin.browserWillAdded")}</p>
                <ul>
                  <For each={j().offered}>
                    {(slug) => <li data-testid={`pair-offered-${slug}`}>{slug}</li>}
                  </For>
                </ul>
                {full()}
                <button type="button" data-testid="pair-confirm" onClick={() => joined().confirm()}>
                  {t("pairJoin.pairBrowser")}
                </button>
              </Show>
              <Show when={j().stage === "joining-networks"}>
                <p>{t("pairJoin.pairing")}</p>
              </Show>
              <Show when={j().stage === "done"}>
                <Show
                  when={j().results.some(pairedOn)}
                  fallback={<p data-testid="pair-not-paired">{t("pairJoin.browserNotPaired")}</p>}
                >
                  <p data-testid="pair-done">{t("pairJoin.browserPaired")}</p>
                </Show>
                <PairResults results={j().results} />
              </Show>
              <Show when={j().stage === "ended"}>
                <p data-testid="pair-ended">{ENDED[j().ended ?? "failed"]}</p>
                <Show when={j().ended === "nothing-to-pair"}>{full()}</Show>
              </Show>
              <Show when={j().stage !== "done" && j().stage !== "ended"}>
                <button type="button" data-testid="pair-cancel" onClick={() => void cancel()}>
                  {t("pairJoin.cancel")}
                </button>
              </Show>
            </>
          );
        }}
      </Show>
      <Show
        when={(() => {
          const s = stage();
          return s.tag === "failed" ? s : null;
        })()}
      >
        {(s) => (
          <p role="alert" data-testid="pair-failed">
            {s().message}
          </p>
        )}
      </Show>
      <Show when={finished()}>
        <a href="/">{t("pairJoin.backGrappa")}</a>
      </Show>
    </main>
  );
};

export default PairJoin;
