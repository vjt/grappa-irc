import { type Component, For, Show } from "solid-js";
import type { NetworkResult } from "./lib/e2e/pairingSession";
import { DEVICE_CAP } from "./lib/e2e/wire";
import { t } from "./lib/i18n";

// issue 2430, X1-crypto — what a pairing came to on each network, one line
// each. Both screens (AddDevicePanel, PairJoin) show the same results in the
// same words, so the words live here once.

const OUTCOME: Record<NetworkResult["outcome"], string> = {
  added: t("pairResults.added"),
  full: t("pairResults.full", { max: DEVICE_CAP }),
  paired: t("pairResults.paired"),
  "list-changed": t("pairResults.listChanged"),
  failed: t("pairResults.failed"),
};

const PairResults: Component<{ results: NetworkResult[] }> = (props) => (
  <Show when={props.results.length > 0}>
    <ul class="pair-results">
      <For each={props.results}>
        {(r) => (
          <li data-testid={`pair-result-${r.network}`}>
            {t("format.colon", { what: r.network, detail: OUTCOME[r.outcome] })}
          </li>
        )}
      </For>
    </ul>
  </Show>
);

export default PairResults;
