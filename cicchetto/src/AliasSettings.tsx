import { type Component, createSignal, For, onMount, Show } from "solid-js";
import { addAlias, aliases, delAlias, editAlias, refreshAliases } from "./lib/aliasList";
import { atKey } from "./lib/byKey";
import { friendlyError } from "./lib/friendlyError";
import { rich, t } from "./lib/i18n";

// #385 — user-defined command aliases settings SUB-PAGE. Mirrors the #356
// watch-lists sub-page structure (reuses the shared settings-* + list/add
// idiom rather than inventing a second one). One section: the alias list
// (/<name> → expansion, edit / × to remove) + a two-field add form (name +
// expansion — an alias is a pair, unlike the single-field keyword list).
// Self-contained: reads the aliasList store directly (like WatchlistsSettings),
// only the ‹ back prop is threaded.
//
// The alias list has no server broadcast (server user_settings), so refresh on
// open; add/del/edit mirror the authoritative {aliases} the store returns. A
// 422 (bad name/expansion, builtin collision, cap) surfaces via friendlyError,
// which renders the per-field message from the envelope.
//
// #409 — a row edits IN PLACE: the "edit" button swaps the display row for the
// two-field form (name + expansion) prefilled with the current values; save
// routes through the store's `editAlias` (one rename-aware full-map PUT). Only
// one row edits at a time (single `editingName` signal), so the edit form's
// testids need no per-row suffix.

const AliasSettings: Component<{ onBack: () => void }> = (props) => {
  const [nameDraft, setNameDraft] = createSignal("");
  const [expansionDraft, setExpansionDraft] = createSignal("");
  const [error, setError] = createSignal<string | null>(null);
  const [busy, setBusy] = createSignal(false);
  // #409 — the name of the row currently being edited (null = none), plus the
  // two edit-field drafts prefilled from the current alias on entry.
  const [editingName, setEditingName] = createSignal<string | null>(null);
  const [editNameDraft, setEditNameDraft] = createSignal("");
  const [editExpansionDraft, setEditExpansionDraft] = createSignal("");

  // No broadcast — refresh the store on open so the list reflects the current
  // server user_settings.
  onMount(() => {
    void refreshAliases().catch((err) => setError(friendlyError(err)));
  });

  const names = () => Object.keys(aliases()).sort();

  const onAdd = async (e: Event) => {
    e.preventDefault();
    const name = nameDraft().trim();
    const expansion = expansionDraft().trim();
    if (name === "" || expansion === "" || busy()) return;
    setError(null);
    setBusy(true);
    try {
      await addAlias(name, expansion);
      setNameDraft("");
      setExpansionDraft("");
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      setBusy(false);
    }
  };

  const onRemove = async (name: string) => {
    setError(null);
    try {
      await delAlias(name);
    } catch (err) {
      setError(friendlyError(err));
    }
  };

  // #409 — enter in-place edit for `name`, prefilling both fields from the
  // current alias. Clears any prior error so a stale message doesn't sit over
  // the edit form.
  const startEdit = (name: string) => {
    setError(null);
    setEditingName(name);
    setEditNameDraft(name);
    setEditExpansionDraft(atKey(aliases(), name) ?? "");
  };

  const cancelEdit = () => {
    setEditingName(null);
    setEditNameDraft("");
    setEditExpansionDraft("");
  };

  const onSaveEdit = async (e: Event) => {
    e.preventDefault();
    const oldName = editingName();
    if (oldName === null) return;
    const name = editNameDraft().trim();
    const expansion = editExpansionDraft().trim();
    if (name === "" || expansion === "" || busy()) return;
    setError(null);
    setBusy(true);
    try {
      await editAlias(oldName, name, expansion);
      cancelEdit();
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      setBusy(false);
    }
  };

  return (
    <section class="settings-subpage aliases-subpage" data-testid="aliases-subpage">
      <header class="settings-subpage-header">
        <button
          type="button"
          class="settings-back"
          data-testid="aliases-back"
          aria-label={t("aliasSettings.backSettingsAria")}
          onClick={props.onBack}
        >
          {t("aliasSettings.back")}
        </button>
        <h3>{t("aliasSettings.aliases")}</h3>
      </header>

      <div class="settings-section" data-testid="aliases-section">
        <p class="settings-section-blurb">
          {rich("aliasSettings.defineOwnSlash", {
            first: <code>{"$1"}</code>,
            last: <code>{"$9"}</code>,
            from: <code>{"$2-"}</code>,
            all: <code>{"$*"}</code>,
            example: <code>{"/alias wii whois $1 $1"}</code>,
            example2: <code>{"/alias k kick $1 $2-"}</code>,
          })}
        </p>
        <ul class="watchlists-list" data-testid="aliases-list">
          <Show
            when={names().length > 0}
            fallback={<li class="watchlists-empty">{t("aliasSettings.noAliasesYet")}</li>}
          >
            <For each={names()}>
              {(name) => (
                <li class="watchlists-item aliases-item" data-testid={`aliases-item-${name}`}>
                  <Show
                    when={editingName() === name}
                    fallback={
                      <>
                        <span class="aliases-name">/{name}</span>
                        <span class="aliases-arrow" aria-hidden="true">
                          →
                        </span>
                        <span class="aliases-expansion">{atKey(aliases(), name)}</span>
                        <button
                          type="button"
                          class="aliases-edit"
                          aria-label={t("aliasSettings.editAliasAria", { name })}
                          onClick={() => startEdit(name)}
                        >
                          {t("aliasSettings.edit")}
                        </button>
                        <button
                          type="button"
                          class="watchlists-remove"
                          aria-label={t("aliasSettings.removeAliasAria", { name })}
                          onClick={() => void onRemove(name)}
                        >
                          ×
                        </button>
                      </>
                    }
                  >
                    {/* #409 — in-place edit form. Reuses the two-field add-form
                        layout (.watchlists-add) for ONE alias-row shape. */}
                    <form class="watchlists-add" onSubmit={(e) => void onSaveEdit(e)}>
                      <input
                        type="text"
                        autocapitalize="none"
                        autocorrect="off"
                        spellcheck={false}
                        placeholder={t("aliasSettings.namePlaceholder")}
                        value={editNameDraft()}
                        data-testid="aliases-edit-name"
                        aria-label={t("aliasSettings.editAliasNameAria", { name })}
                        onInput={(e) => setEditNameDraft(e.currentTarget.value)}
                      />
                      <input
                        type="text"
                        autocapitalize="none"
                        autocorrect="off"
                        spellcheck={false}
                        placeholder={t("aliasSettings.expansionEGPlaceholder")}
                        value={editExpansionDraft()}
                        data-testid="aliases-edit-expansion"
                        aria-label={t("aliasSettings.editAliasExpansionAria", { name })}
                        onInput={(e) => setEditExpansionDraft(e.currentTarget.value)}
                      />
                      <button
                        type="submit"
                        class="watchlists-add-btn"
                        data-testid="aliases-edit-save"
                        disabled={busy()}
                      >
                        {t("aliasSettings.save")}
                      </button>
                      <button
                        type="button"
                        class="aliases-edit"
                        data-testid="aliases-edit-cancel"
                        onClick={cancelEdit}
                      >
                        {t("aliasSettings.cancel")}
                      </button>
                    </form>
                  </Show>
                </li>
              )}
            </For>
          </Show>
        </ul>
        <form class="watchlists-add" onSubmit={(e) => void onAdd(e)}>
          <input
            type="text"
            autocapitalize="none"
            autocorrect="off"
            spellcheck={false}
            placeholder={t("aliasSettings.namePlaceholder")}
            value={nameDraft()}
            data-testid="aliases-name-add"
            onInput={(e) => setNameDraft(e.currentTarget.value)}
          />
          <input
            type="text"
            autocapitalize="none"
            autocorrect="off"
            spellcheck={false}
            placeholder={t("aliasSettings.expansionEGPlaceholder")}
            aria-label={t("aliasSettings.newAliasExpansionAria")}
            value={expansionDraft()}
            data-testid="aliases-expansion-add"
            onInput={(e) => setExpansionDraft(e.currentTarget.value)}
          />
          <button type="submit" class="watchlists-add-btn" disabled={busy()}>
            {t("aliasSettings.add")}
          </button>
        </form>
        <Show when={error()}>
          {(msg) => (
            <p class="watchlists-error" data-testid="aliases-error">
              {msg()}
            </p>
          )}
        </Show>
      </div>
    </section>
  );
};

export default AliasSettings;
