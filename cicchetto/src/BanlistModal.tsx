import { type Component, createEffect, createSignal, For, on, Show } from "solid-js";
import type { BanlistBundle } from "./lib/api";
import { createBackdropDismiss } from "./lib/backdropDismiss";
import { banlistCardBySlug } from "./lib/banlistCard";
import { banlistModalState, closeBanlistModal, openBanlistModal } from "./lib/banlistModal";
import { type BanMaskForm, buildBanMask } from "./lib/banMask";
import { ownHoldsChannelEditorSigil } from "./lib/channelEditPerm";
import { canonicalChannel, channelKey } from "./lib/channelKey";
import { formatDateTime } from "./lib/dateFormat";
import { friendlyError } from "./lib/friendlyError";
import { rich, t } from "./lib/i18n";
import { isupportForNetwork } from "./lib/isupport";
import { listModeInside, listModeLabel, listModeTitle } from "./lib/listModes";
import { networks } from "./lib/networks";
import { createOverlayLock } from "./lib/overlayScrollLock";
import {
  pushChannelBan,
  pushChannelBanlist,
  pushChannelUnban,
  resolveUserhost,
} from "./lib/socket";
import { NoReply } from "./lib/transportFailure";

// #386 — ban-management modal. The interactive `/banlist` surface: list the
// channel's `+b` masks (mask · set-by · time), ADD a ban via an easy mask
// builder (nick → one of three forms), and REMOVE a ban in one click.
// Supersedes the #376 inline BanlistCard (mirrors how the #169 /who modal
// replaced the inline WHO dump) — one code path, `/banlist` opens THIS.
//
// Data sources (all server-owned, cic mirrors — no client state origination):
//   * ban rows ← the #376 `banlist_bundle` store (`banlistCardBySlug`),
//     queried by this modal via `pushChannelBanlist`: on open, on a mode
//     switch, after an edit, and on Refresh. Openers only set the target.
//   * op-gate HINT ← `ownHoldsChannelEditorSigil` (op `@` or halfop `%`; the
//     same o+h derivation ModeModal uses). vjt decision #2: this is only a
//     visual de-emphasis — the mutating actions stay ALWAYS CLICKABLE, because
//     ChanServ/IRCop authority never shows in the members map. The ircd's 482
//     is the real gate and surfaces as an inline error.
//   * mask components (user/host) ← the on-demand `resolveUserhost` lookup
//     (cic has no per-member host); a cache MISS is fail-closed (vjt decision
//     #1: no wider-mask guess — surface "run /whois first").
//
// #1251 — the surface is now EVERY type-A list the network offers, not just
// `+b`: the mode switcher renders `isupport.listModesQueryable` (server data,
// never derived here) and each switch re-queries. Editing stays `+b`-only —
// the ADD/REMOVE path goes through the `ban`/`unban` verbs, which derive a
// mask from a bare nick and chunk per ISUPPORT `MODES=`; generalising that is
// a separate verb pair, not a widened modal. For the other lists this is a
// viewer, and the hint points at the `/mode` form that edits them.

// cic owns time formatting (moved from the #376 BanlistCard). `set_ts` is the
// raw upstream unix-epoch STRING; render it through the ONE date renderer
// (issue 2270 — a bare `toLocaleString()` here took its notation from the
// browser UI language, so an English-language device in Italy read `mm/dd`),
// NaN-guarded.
function formatBanSetAt(setTs: string | null): string | null {
  if (setTs === null) return null;
  const epoch = Number.parseInt(setTs, 10);
  if (Number.isNaN(epoch)) return setTs; // defensive: non-numeric → show raw
  return formatDateTime(epoch * 1000);
}

// The three mask-builder forms (issue #386). Default "host" — vjt decision #1
// (host-ban, the offender's host verbatim, no domain/octet wildcard).
const FORMS: { value: BanMaskForm; label: string }[] = [
  { value: "host", label: "*!*@host" },
  { value: "nick", label: "nick!*@*" },
  { value: "user_host", label: "*!user@host" },
];

const BanlistModal: Component = () => {
  const target = () => banlistModalState();
  const [maskInput, setMaskInput] = createSignal("");
  const [form, setForm] = createSignal<BanMaskForm>("host");
  // What an add or a remove ended in. Kept apart from a refused list query, so
  // the re-query after one edit cannot wipe the refusal of another.
  const [editError, setEditError] = createSignal<string | null>(null);

  const networkId = (): number | undefined => {
    const shown = target();
    return shown ? networks()?.find((n) => n.slug === shown.networkSlug)?.id : undefined;
  };

  // Rows for THIS modal's channel AND mode. The #376 store holds one bundle
  // per network; show it only when its (folded) channel matches the modal
  // target, so a stale prior-channel bundle doesn't flash during the
  // open→re-query. #1251 adds the mode to that guard for the same reason:
  // after switching b→e the ban bundle is still the newest one in the store,
  // and rendering it under an "Exempts" heading would be a lie.
  const bundle = () => {
    const shown = target();
    if (!shown) return undefined;
    const b = banlistCardBySlug()[shown.networkSlug];
    if (!b) return undefined;
    if (b.mode !== shown.mode) return undefined;
    return canonicalChannel(b.channel) === canonicalChannel(shown.channel) ? b : undefined;
  };

  // #1251 — the letters this NETWORK can be asked for, straight from 005 (the
  // server publishes the intersection with what it can parse). Never derived
  // here; an unseeded network falls back to the shared default table.
  const queryableModes = (): string[] => {
    const id = networkId();
    return id === undefined ? [] : isupportForNetwork(id).listModesQueryable;
  };

  // Editing is `+b` only for now — `ban`/`unban` are the verbs that derive a
  // mask from a bare nick and chunk per ISUPPORT MODES=. The other lists are
  // read-only here and edited with `/mode #chan +e <mask>`.
  const editable = (): boolean => (target()?.mode ?? "b") === "b";

  const switchMode = (mode: string): void => {
    const shown = target();
    const id = networkId();
    if (!shown || id === undefined || shown.mode === mode) return;
    openBanlistModal(shown.networkSlug, shown.channel, mode);
  };

  // Op-gate HINT only (never a hard block, vjt decision #2).
  const canEdit = (): boolean => {
    const shown = target();
    const id = networkId();
    if (!shown || id === undefined) return false;
    return ownHoldsChannelEditorSigil(
      shown.networkSlug,
      channelKey(shown.networkSlug, shown.channel),
      id,
    );
  };

  // Ask for the list on screen. The rows arrive as a bundle; a refusal arrives
  // only as the push's rejection (issue 2738), long after in the worst case, so
  // only the latest query's counts. `had` is the list on screen when it was
  // asked.
  const [refused, setRefused] = createSignal<{
    error: unknown;
    had: BanlistBundle | undefined;
  } | null>(null);
  let latest = 0;
  const refresh = (): void => {
    const query = ++latest;
    setRefused(null);
    const shown = target();
    const id = networkId();
    if (!shown || id === undefined) return;
    const had = bundle();
    pushChannelBanlist(id, shown.channel, shown.mode).catch((error: unknown) => {
      if (query === latest) setRefused({ error, had });
    });
  };

  // `NoReply` means "unknown", and rows that came since are the answer. What the
  // server did refuse stays said.
  const listError = (): string | null => {
    const r = refused();
    if (r === null) return null;
    const rows = bundle();
    if (r.error instanceof NoReply && rows !== undefined && rows !== r.had) return null;
    return t("banlist.couldntLoadList", { reason: friendlyError(r.error) });
  };

  // Every new target, a reopening on the same list included, starts clean and
  // asks for its list. This is the ONE place an open turns into a query.
  createEffect(
    on(target, () => {
      setEditError(null);
      refresh();
    }),
  );

  const onAdd = async (): Promise<void> => {
    setEditError(null);
    const shown = target();
    const id = networkId();
    if (!shown || id === undefined) return;
    const raw = maskInput().trim();
    if (raw === "") {
      setEditError(t("banlist.enterNickMask"));
      return;
    }

    // An explicit mask (already carries !/@/*) passes verbatim; a bare nick
    // goes through the mask builder for the selected form.
    let mask: string | null;
    if (/[!@*]/.test(raw)) {
      mask = raw;
    } else if (form() === "nick") {
      mask = buildBanMask("nick", { nick: raw, user: null, host: null });
    } else {
      // host / user_host need the offender's userhost — on-demand lookup,
      // fail-closed on a miss (no wider guess).
      let uh: { user: string; host: string } | null;
      try {
        uh = await resolveUserhost(id, raw);
      } catch (e) {
        setEditError(t("banlist.couldntLookUp", { nick: raw, reason: friendlyError(e) }));
        return;
      }
      mask = uh ? buildBanMask(form(), { nick: raw, user: uh.user, host: uh.host }) : null;
      if (mask === null) {
        setEditError(t("banlist.hostUnknownRun", { nick: raw }));
        return;
      }
    }

    // Narrow away the `nick`-form builder's `string | null` (never null for a
    // present nick, but tsc can't prove it) before the push.
    if (mask === null) {
      setEditError(t("banlist.couldntBuildBan"));
      return;
    }

    try {
      await pushChannelBan(id, shown.channel, mask);
      setMaskInput("");
      refresh();
    } catch (e) {
      setEditError(t("banlist.banFailed", { reason: friendlyError(e) }));
    }
  };

  const onRemove = async (mask: string): Promise<void> => {
    setEditError(null);
    const shown = target();
    const id = networkId();
    if (!shown || id === undefined) return;
    try {
      await pushChannelUnban(id, shown.channel, mask);
      refresh();
    } catch (e) {
      setEditError(t("banlist.unbanFailed", { reason: friendlyError(e) }));
    }
  };

  // Overlay refcount so the covered pane freezes + #232 shared Esc-to-close.
  createOverlayLock(() => banlistModalState() !== null, ".banlist-modal", closeBanlistModal);

  // issue 1831 — the scrim dismisses on the press it began, not on any click
  // that happens to land on it. See lib/backdropDismiss.ts for the tap that
  // used to close this modal in the same gesture that opened it.
  const backdropDismiss = createBackdropDismiss(closeBanlistModal);

  return (
    <Show when={target()}>
      {(shown) => (
        // biome-ignore lint/a11y/useKeyWithClickEvents: backdrop close-on-outside; Esc via the shared overlay stack
        // biome-ignore lint/a11y/noStaticElementInteractions: backdrop is non-interactive scrim
        <div
          class="modal-backdrop modal-backdrop-viewport banlist-modal-backdrop"
          onPointerDown={backdropDismiss.onPointerDown}
          onClick={backdropDismiss.onClick}
        >
          {/* biome-ignore lint/a11y/useKeyWithClickEvents: inner dialog onClick only stops backdrop-click propagation; Esc closes via the shared overlay stack */}
          <div
            role="dialog"
            aria-modal="true"
            aria-labelledby="banlist-modal-title"
            class="banlist-modal"
            data-testid="banlist-modal"
            onClick={(e) => e.stopPropagation()}
            tabIndex={-1}
          >
            <header class="banlist-modal-header">
              <h2 id="banlist-modal-title">
                {listModeTitle(shown().mode, shown().channel)}
                <Show when={!canEdit()}>
                  <span class="banlist-modal-hint"> {t("banlist.notOppedServer")}</span>
                </Show>
              </h2>
              <button
                type="button"
                class="modal-chrome-button banlist-modal-close"
                aria-label={t("banlist.closeBanListAria")}
                onClick={closeBanlistModal}
              >
                ×
              </button>
            </header>

            <div class="banlist-modal-body">
              <For each={[editError(), listError()].filter((e) => e !== null)}>
                {(message) => (
                  <p class="banlist-modal-error" data-testid="banlist-modal-error">
                    {message}
                  </p>
                )}
              </For>

              {/* #1251 — one button per list this network offers. Rendered
                  only when there is a choice to make: on a network with a
                  single queryable list the switcher would be furniture. */}
              <Show when={queryableModes().length > 1}>
                <div class="banlist-modal-modes" data-testid="banlist-mode-switcher">
                  <For each={queryableModes()}>
                    {(mode) => (
                      <button
                        type="button"
                        class="banlist-modal-mode-btn"
                        classList={{ "banlist-modal-mode-active": mode === shown().mode }}
                        aria-pressed={mode === shown().mode}
                        data-testid={`banlist-mode-${mode}`}
                        onClick={() => switchMode(mode)}
                      >
                        {listModeLabel(mode)}
                      </button>
                    )}
                  </For>
                </div>
              </Show>

              <Show when={!editable()}>
                <p class="banlist-modal-readonly muted" data-testid="banlist-modal-readonly">
                  {rich("banlist.readOnlyHere", {
                    command: <code>{`/mode ${shown().channel} +${shown().mode} <mask>`}</code>,
                  })}
                </p>
              </Show>

              {/* Add row — de-emphasised when not opped, but ALWAYS clickable. */}
              <Show when={editable()}>
                <div class="banlist-modal-add" classList={{ "banlist-modal-deemph": !canEdit() }}>
                  <input
                    type="text"
                    class="banlist-modal-add-input"
                    data-testid="banlist-add-input"
                    aria-label={t("banlist.nickMaskBanAria")}
                    placeholder={t("banlist.nickMaskPlaceholder")}
                    value={maskInput()}
                    onInput={(e) => setMaskInput(e.currentTarget.value)}
                    onKeyDown={(e) => {
                      if (e.key === "Enter") void onAdd();
                    }}
                  />
                  <select
                    class="banlist-modal-add-form"
                    data-testid="banlist-add-form"
                    aria-label={t("banlist.banMaskFormAria")}
                    value={form()}
                    onChange={(e) => setForm(e.currentTarget.value as BanMaskForm)}
                  >
                    <For each={FORMS}>{(f) => <option value={f.value}>{f.label}</option>}</For>
                  </select>
                  <button
                    type="button"
                    class="banlist-modal-add-btn"
                    data-testid="banlist-add-btn"
                    onClick={() => void onAdd()}
                  >
                    {t("banlist.addBan")}
                  </button>
                </div>
              </Show>

              <Show
                when={bundle()}
                fallback={
                  <Show when={listError() === null}>
                    <p class="banlist-modal-empty muted">
                      {t("banlist.loading", { list: listModeInside(shown().mode) })}
                    </p>
                  </Show>
                }
              >
                {(b) => (
                  <Show
                    when={b().entries.length > 0}
                    fallback={
                      <p class="banlist-modal-empty muted">
                        {t("banlist.noSet", {
                          list: listModeInside(shown().mode),
                          channel: shown().channel,
                        })}
                      </p>
                    }
                  >
                    <ul class="banlist-modal-rows">
                      <For each={b().entries}>
                        {(entry) => (
                          <li class="banlist-modal-row">
                            <span class="banlist-modal-mask">{entry.mask}</span>
                            <Show when={entry.setter}>
                              <span class="banlist-modal-setter muted">
                                {t("banlist.set", { nick: entry.setter ?? "" })}
                              </span>
                            </Show>
                            <Show when={formatBanSetAt(entry.set_ts)}>
                              {(time) => <span class="banlist-modal-time muted">{time()}</span>}
                            </Show>
                            <Show when={editable()}>
                              <button
                                type="button"
                                class="banlist-modal-remove"
                                classList={{ "banlist-modal-deemph": !canEdit() }}
                                data-testid="banlist-remove-btn"
                                aria-label={t("banlist.removeBanAria", { mask: entry.mask })}
                                onClick={() => void onRemove(entry.mask)}
                              >
                                ×
                              </button>
                            </Show>
                          </li>
                        )}
                      </For>
                    </ul>
                  </Show>
                )}
              </Show>
            </div>

            <footer class="banlist-modal-footer">
              <button
                type="button"
                class="banlist-modal-refresh"
                data-testid="banlist-refresh"
                onClick={refresh}
              >
                {t("banlist.refresh")}
              </button>
            </footer>
          </div>
        </div>
      )}
    </Show>
  );
};

export default BanlistModal;
