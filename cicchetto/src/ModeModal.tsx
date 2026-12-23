import { type Component, createSignal, For, Show } from "solid-js";
import { createBackdropDismiss } from "./lib/backdropDismiss";
import { ownHoldsChannelEditorSigil } from "./lib/channelEditPerm";
import { channelKey } from "./lib/channelKey";
import { type AvailableMode, availableModes, sanitizeModeParam } from "./lib/channelModes";
import { modesByChannel } from "./lib/channelTopic";
import { t } from "./lib/i18n";
import { isupportForNetwork } from "./lib/isupport";
import { closeModeModal, modeModalState } from "./lib/modeModal";
import { networks } from "./lib/networks";
import { runOpsVerb } from "./lib/opsMenu";
import { createOverlayLock } from "./lib/overlayScrollLock";
import { pushChannelMode } from "./lib/socket";

// #216 — /mode viewer/editor modal. Opened by compose.ts (`/mode #chan`
// / bare `/mode`) and by tapping the `.topic-bar-modes` indicator in
// TopicBar. Shows the channel's current modes as chunky retro toggle
// buttons, each carrying a short description; a chanop (or halfop) can
// toggle a mode ON/OFF, a plain user sees them read-only.
//
// Data sources (all server-owned, cic mirrors — no client state
// origination):
//   * available toggles ← `isupportForNetwork(networkId)` fed into
//     `availableModes/1` (the network's CHANMODES B/C/D classes; PREFIX
//     membership + type-A list modes are excluded — see channelModes.ts).
//   * current modes     ← `modesByChannel[key]` (from 324 / MODE events).
//   * edit gate         ← own-nick's modes in `membersByChannel[key]`
//     (the exact `ownModes` derivation MembersPane uses for its ops
//     menu — no parallel state).
//
// Editing pushes the same `mode` WS verb the `/mode #chan +s` command
// uses (one feature, one code path): toggling an ACTIVE flag mode off
// sends `-<letter>`, an inactive one on sends `+<letter>`.
//
// #240 — param modes (type B key `+k`, type C limit `+l`) render a value
// INPUT instead of a bare toggle: an op types the key/limit and hits Set
// to send `+<letter> <value>`, or Remove to unset. Type B keeps its arg
// on unset (`-k <key>`, bahamut requires it); type C unsets bare (`-l`).
// The `params` arg on the same `mode` WS verb already carried this — the
// #216 MVP just never surfaced the input (was read-only). A non-op still
// sees the current value read-only.
//
// Overlay: registers `createOverlayLock` so the covered ScrollbackPane
// freezes its scroll position while the modal is up — the
// new-covering-modal-must-push-overlay-refcount contract (#219-general).

// A single param-taking mode row (#240). Local `draft` signal holds the
// operator's in-progress value; Set sanitises it (single non-empty wire
// token) and fires `onSet`, Remove fires `onUnset`. Reactive props are
// accessors so the row reflects WS-driven mode/param changes live.
const ParamModeRow: Component<{
  mode: AvailableMode;
  active: () => boolean;
  paramValue: () => string | null;
  canEdit: () => boolean;
  onSet: (value: string) => void;
  onUnset: () => void;
}> = (props) => {
  const [draft, setDraft] = createSignal("");

  const submit = (): void => {
    const value = sanitizeModeParam(draft());
    if (value === null) return; // empty / whitespace — nothing to send.
    props.onSet(value);
    setDraft("");
  };

  return (
    <div
      class="mode-modal-param-row"
      classList={{ "mode-modal-param-row-active": props.active() }}
      data-testid={`mode-param-row-${props.mode.letter}`}
    >
      <span class="mode-modal-toggle-flag">+{props.mode.letter}</span>
      <span class="mode-modal-toggle-label">{props.mode.label}</span>
      <Show when={props.active() && props.paramValue() !== null}>
        <span class="mode-modal-toggle-param">{props.paramValue()}</span>
      </Show>
      <span class="mode-modal-toggle-desc">{props.mode.desc}</span>
      <Show when={props.canEdit()}>
        <div class="mode-modal-param-controls">
          <input
            type="text"
            class="mode-modal-param-input"
            data-testid={`mode-param-input-${props.mode.letter}`}
            aria-label={t("mode.valueAria", { mode: props.mode.label })}
            placeholder={props.active() ? t("mode.newValuePlaceholder") : props.mode.label}
            value={draft()}
            onInput={(e) => setDraft(e.currentTarget.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") submit();
            }}
          />
          <button
            type="button"
            class="mode-modal-param-btn"
            data-testid={`mode-param-set-${props.mode.letter}`}
            onClick={submit}
          >
            {t("mode.set")}
          </button>
          <Show when={props.active()}>
            <button
              type="button"
              class="mode-modal-param-btn"
              data-testid={`mode-param-remove-${props.mode.letter}`}
              onClick={() => props.onUnset()}
            >
              {t("mode.remove")}
            </button>
          </Show>
        </div>
      </Show>
    </div>
  );
};

const ModeModal: Component = () => {
  const target = () => modeModalState();

  const key = () => {
    const shown = target();
    return shown ? channelKey(shown.networkSlug, shown.channel) : null;
  };

  const networkId = (): number | undefined => {
    const shown = target();
    if (!shown) return undefined;
    return networks()?.find((n) => n.slug === shown.networkSlug)?.id;
  };

  // #975 — "no cache entry" and "an entry that lists no modes" are
  // DIFFERENT facts and the modal must not conflate them. The cache is only
  // ever seeded by the 324 the server queries on JOIN, so a missing key
  // means the session is not in the channel and cic simply does not know;
  // rendering the toggle grid all-off would state `+` (no modes set) as
  // fact. An entry present with an empty `modes` array is a real answer and
  // still renders the grid.
  const modesKnown = (): boolean => {
    const k = key();
    return k !== null && modesByChannel()[k] !== undefined;
  };

  // Current channel modes (letters + params) from the server-seeded cache.
  const currentModes = (): string[] => {
    const k = key();
    return k ? (modesByChannel()[k]?.modes ?? []) : [];
  };
  const currentParams = (): Record<string, string | null> => {
    const k = key();
    return k ? (modesByChannel()[k]?.params ?? {}) : {};
  };

  // The togglable modes for this network, derived from ISUPPORT.
  const toggles = (): AvailableMode[] => {
    const id = networkId();
    if (id === undefined) return [];
    return availableModes(isupportForNetwork(id));
  };

  // Own-nick's modes in this channel — the chanop edit gate. Same
  // derivation as MembersPane (own IRC nick via ownNickForNetwork, looked
  // up in membersByChannel; no parallel state). Editing is allowed for
  // op (@) or halfop (%).
  const canEdit = (): boolean => {
    const shown = target();
    const k = key();
    const id = networkId();
    if (!shown || !k || id === undefined) return false;
    // Edit gate = op-or-higher (+ halfop), derived from the network's
    // ISUPPORT PREFIX ranking so founder/admin sigils on PREFIX-rich
    // networks aren't wrongly locked out — the shared `channelEditPerm`
    // derivation TopicBar's +t topic gate reuses (#74).
    return ownHoldsChannelEditorSigil(shown.networkSlug, k, id);
  };

  const isActive = (letter: string): boolean => currentModes().includes(letter);

  const onToggle = (m: AvailableMode): void => {
    if (!canEdit()) return;
    const id = networkId();
    const shown = target();
    if (id === undefined || !shown) return;
    const sign = isActive(m.letter) ? "-" : "+";
    runOpsVerb(
      t("mode.change", { mode: `${sign}${m.letter}` }),
      pushChannelMode(id, shown.channel, `${sign}${m.letter}`, []),
    );
  };

  // #240 — set a param mode to a value: `+<letter> <value>`.
  const onSetParam = (m: AvailableMode, value: string): void => {
    if (!canEdit()) return;
    const id = networkId();
    const shown = target();
    if (id === undefined || !shown) return;
    runOpsVerb(
      t("mode.change", { mode: `+${m.letter}` }),
      pushChannelMode(id, shown.channel, `+${m.letter}`, [value]),
    );
  };

  // #240 — unset a param mode. Type B (key) keeps its arg (`-k <key>`,
  // bahamut requires it); type C (limit) unsets bare (`-l`).
  const onUnsetParam = (m: AvailableMode): void => {
    if (!canEdit()) return;
    const id = networkId();
    const shown = target();
    if (id === undefined || !shown) return;
    const current = currentParams()[m.letter] ?? null;
    const params = m.paramOnUnset && current !== null ? [current] : [];
    runOpsVerb(
      t("mode.change", { mode: `-${m.letter}` }),
      pushChannelMode(id, shown.channel, `-${m.letter}`, params),
    );
  };

  // Overlay refcount so ScrollbackPane freezes while the modal covers it +
  // #232 shared Esc-to-close (topmost-first, focus-independent — same
  // close verb the × / backdrop use).
  createOverlayLock(() => modeModalState() !== null, ".mode-modal", closeModeModal);

  // issue 1831 — the scrim dismisses on the press it began, not on any click
  // that happens to land on it. Bare `/mode` and the TopicBar modes button
  // call the SAME `openModeModal`; only the first mounted this scrim under a
  // finger whose synthesised click had not been dispatched yet.
  const backdropDismiss = createBackdropDismiss(closeModeModal);

  return (
    <Show when={target()} keyed>
      {(shown) => (
        // biome-ignore lint/a11y/useKeyWithClickEvents: backdrop close-on-outside; Esc via the shared overlay stack (keybindings → runTopmostOverlayEscape)
        // biome-ignore lint/a11y/noStaticElementInteractions: backdrop is non-interactive scrim
        <div
          class="modal-backdrop modal-backdrop-viewport mode-modal-backdrop"
          onPointerDown={backdropDismiss.onPointerDown}
          onClick={backdropDismiss.onClick}
        >
          {/* biome-ignore lint/a11y/useKeyWithClickEvents: inner dialog onClick only stops backdrop-click propagation; Esc closes via the shared overlay stack */}
          <div
            role="dialog"
            aria-modal="true"
            aria-labelledby="mode-modal-title"
            class="mode-modal"
            data-testid="mode-modal"
            onClick={(e) => e.stopPropagation()}
            tabIndex={-1}
          >
            <header class="mode-modal-header">
              <h2 id="mode-modal-title">
                {t("mode.channelModes", { channel: shown.channel })}
                <Show when={!canEdit()}>
                  <span class="mode-modal-readonly"> {t("mode.readOnly")}</span>
                </Show>
              </h2>
              <button
                type="button"
                class="modal-chrome-button mode-modal-close"
                aria-label={t("mode.closeModesAria")}
                onClick={closeModeModal}
              >
                ×
              </button>
            </header>
            <div class="mode-modal-body">
              <Show
                when={modesKnown()}
                fallback={
                  <p class="mode-modal-unknown" data-testid="mode-modal-unknown">
                    {t("mode.modesUnknownNot")}
                  </p>
                }
              >
                <For each={toggles()}>
                  {(m) => (
                    <Show
                      when={m.takesParam}
                      fallback={
                        // The testid is the only unambiguous handle on a
                        // toggle: bahamut ships both +m ("moderated") and +M
                        // ("moderated (reg'd)"), so the accessible name does
                        // not identify a mode. Keyed by letter, like the
                        // ParamModeRow testids above.
                        <button
                          type="button"
                          class="mode-modal-toggle"
                          data-testid={`mode-toggle-${m.letter}`}
                          classList={{ "mode-modal-toggle-active": isActive(m.letter) }}
                          aria-pressed={isActive(m.letter)}
                          aria-disabled={!canEdit()}
                          aria-label={`${m.label} (+${m.letter})`}
                          onClick={() => onToggle(m)}
                        >
                          <span class="mode-modal-toggle-flag">+{m.letter}</span>
                          <span class="mode-modal-toggle-label">{m.label}</span>
                          <span class="mode-modal-toggle-desc">{m.desc}</span>
                        </button>
                      }
                    >
                      <ParamModeRow
                        mode={m}
                        active={() => isActive(m.letter)}
                        paramValue={() => currentParams()[m.letter] ?? null}
                        canEdit={canEdit}
                        onSet={(value) => onSetParam(m, value)}
                        onUnset={() => onUnsetParam(m)}
                      />
                    </Show>
                  )}
                </For>
              </Show>
            </div>
          </div>
        </div>
      )}
    </Show>
  );
};

export default ModeModal;
