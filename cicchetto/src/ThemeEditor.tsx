import { type Component, createEffect, createResource, createSignal, For, Show } from "solid-js";
import { ApiError } from "./lib/api";
import { token } from "./lib/auth";
import { applyCustomTheme, getAppliedThemePayload } from "./lib/customTheme";
import { friendlyApiError } from "./lib/friendlyApiError";
import { t } from "./lib/i18n";
import { createOverlayLock } from "./lib/overlayScrollLock";
import {
  bumpThemesRevision,
  clearBackground,
  closeThemeEditor,
  EDITOR_BASE_KEYS,
  EDITOR_MODE_KEYS,
  EDITOR_NICK_KEYS,
  persistThemeDraft,
  setBackgroundBuiltin,
  setBackgroundUpload,
  themeEditorState,
} from "./lib/themeEditor";
import type { ThemeColorKey, ThemeFontFamily, TokenPayload } from "./lib/themesApi";
import { listBuiltinBackgrounds, uploadBackground } from "./lib/themesApi";

// #75 producer path — the theme editor overlay.
//
// A pane-covering modal (opened from ThemeGallery's "new"/"edit" entry
// points) that edits a draft TokenPayload with LIVE client-side preview:
// every change re-applies the draft via `applyCustomTheme` so the whole
// app re-paints in real time. Preview is client-only (cic NEVER
// originates the server active theme); Save persists via createTheme /
// updateTheme then `activateTheme` (server round-trip → authoritative
// re-apply). Cancel / ESC / backdrop RESTORE the pre-open applied theme
// so an abandoned edit leaves no draft applied.
//
// Overlay scroll-lock + ESC ride the shared createOverlayLock wiring
// (`.theme-editor-modal`) — a new pane-covering modal MUST refcount the
// lock or it yanks iOS scroll (feedback_new_covering_modal_must_push…).

// Color pickers grouped by role (EDITOR_*_KEYS live in lib/themeEditor,
// pinned against customTheme.COLOR_KEYS by a unit test). `--font-mono`
// families are the closed allow-list.
const FONT_FAMILIES: ThemeFontFamily[] = [
  "mono-default",
  "jetbrains-mono",
  "fira-code",
  "iosevka",
  "hack",
  "cascadia-code",
  "source-code-pro",
  "ibm-plex-mono",
];

const ThemeEditor: Component = () => {
  // Snapshot of the applied theme at open — restored on cancel so an
  // abandoned edit never leaks a draft. Held at component scope so the
  // top-level overlay-lock onEscape can restore it (the per-open draft
  // lives inside the keyed block below).
  let snapshot: TokenPayload | null = null;

  // Component-scope so the top-level overlay-lock onEscape / backdrop can
  // see it: a save in flight already dispatched createTheme→activateTheme,
  // so a "cancel" mid-save would restore the snapshot yet the save still
  // lands + activates. No-op the close paths while saving instead.
  const [saving, setSaving] = createSignal(false);

  // #294 — the server-owned built-in background catalog for the picker.
  // GATED on editor-open (source is `false` while closed) so it NEVER fetches
  // at boot: ThemeEditor is mounted at Shell boot with the modal closed, and a
  // boot-time GET /themes/backgrounds against an unresolved/fake token would
  // 401 → trip the shared on401 → clear the token → bounce (the frozen-splash
  // e2e class, feedback_boot_auth_fetch_breaks_freeze_e2e). cic never hard-codes
  // the closed set (it would drift from the server sanitizer); empty on failure
  // — the upload path still works.
  const [builtins] = createResource(
    () => (themeEditorState() !== null ? token() : false),
    async (bearer) => {
      try {
        return await listBuiltinBackgrounds(bearer);
      } catch {
        return [];
      }
    },
  );

  const cancel = () => {
    if (saving()) return;
    applyCustomTheme(snapshot);
    closeThemeEditor();
  };

  createOverlayLock(() => themeEditorState() !== null, ".theme-editor-modal", cancel);

  const errMessage = (e: unknown): string => {
    if (!(e instanceof ApiError)) return t("themeEditor.somethingWentWrong");
    // #333 — the `(subject_id, name)` unique index surfaces as a
    // `validation_failed`. Ecto attaches the unique-constraint error to the
    // SUBJECT-id field (`user_id` for users, `visitor_id` for visitors), not
    // `name` — and that composite index is the ONLY uniqueness a theme
    // create/update can violate. The name input is maxlength-60 (too-long
    // can't happen) and an empty name is guarded before save, so any of those
    // field-errors here means the name is already taken by one of the
    // caller's own themes — say so explicitly instead of the generic "please
    // fix …" that leaks the raw field (the muted failure #333 item 4 flags).
    const fieldErrors = e.info.field_errors as Record<string, string[]> | undefined;
    const nameTaken =
      fieldErrors?.user_id !== undefined ||
      fieldErrors?.visitor_id !== undefined ||
      fieldErrors?.name !== undefined;
    if (e.code === "validation_failed" && nameTaken) {
      return t("themeEditor.alreadyOwnTheme");
    }
    return friendlyApiError(e);
  };

  return (
    <Show when={themeEditorState()} keyed>
      {(seed) => {
        // Capture the restore point BEFORE any preview apply. Live preview
        // never writes the cache, so this is the pre-edit active theme.
        snapshot = getAppliedThemePayload();

        const initial: TokenPayload =
          seed.mode === "edit"
            ? structuredClone(seed.theme.payload as TokenPayload)
            : structuredClone(seed.basePayload);

        const [draft, setDraft] = createSignal<TokenPayload>(initial);
        const [name, setName] = createSignal(seed.mode === "edit" ? seed.theme.name : "");
        const [error, setError] = createSignal<string | null>(null);
        setSaving(false); // reset the component-scope flag per open

        // LIVE preview — re-paint the whole app on every draft change.
        createEffect(() => applyCustomTheme(draft()));

        const setColor = (key: ThemeColorKey, value: string) =>
          setDraft((d) => ({ ...d, colors: { ...d.colors, [key]: value } }));
        const setFont = (f: ThemeFontFamily) => setDraft((d) => ({ ...d, font_family: f }));
        const setOpacity = (o: number) =>
          setDraft((d) => ({ ...d, background: { ...d.background, opacity: o } }));
        // #294 — background is one source at a time (upload XOR built-in);
        // the pure helpers clear the other on select.
        const selectBuiltin = (key: string) =>
          setDraft((d) => ({ ...d, background: setBackgroundBuiltin(d.background, key) }));
        const clearBg = () =>
          setDraft((d) => ({ ...d, background: clearBackground(d.background) }));

        const uploadFrom = async (source: { file: File } | { url: string }) => {
          const bearer = token();
          if (bearer === null) return;
          setError(null);
          try {
            const { image_id } = await uploadBackground(bearer, source);
            setDraft((d) => ({ ...d, background: setBackgroundUpload(d.background, image_id) }));
          } catch (e) {
            setError(errMessage(e));
          }
        };

        const [bgUrl, setBgUrl] = createSignal("");

        const save = async () => {
          const bearer = token();
          if (bearer === null) return;
          const trimmed = name().trim();
          if (trimmed === "") {
            setError(t("themeEditor.giveThemeName"));
            return;
          }
          setSaving(true);
          setError(null);
          try {
            await persistThemeDraft(bearer, seed, trimmed, draft());
            bumpThemesRevision();
            // Saved + activated — keep the applied theme (do NOT restore).
            closeThemeEditor();
          } catch (e) {
            setError(errMessage(e));
          } finally {
            setSaving(false);
          }
        };

        const colorRow = (key: ThemeColorKey) => (
          <label class="theme-editor-color-row">
            <span class="theme-editor-color-label">{key}</span>
            <input
              type="color"
              class="theme-editor-color-input"
              data-testid={`theme-editor-color-${key}`}
              value={draft().colors[key]}
              onInput={(e) => setColor(key, e.currentTarget.value)}
            />
          </label>
        );

        return (
          // biome-ignore lint/a11y/useKeyWithClickEvents: backdrop close-on-outside; Esc via the shared overlay stack (keybindings → runTopmostOverlayEscape)
          // biome-ignore lint/a11y/noStaticElementInteractions: backdrop is non-interactive scrim
          <div class="theme-editor-backdrop" onClick={cancel}>
            {/* biome-ignore lint/a11y/useKeyWithClickEvents: inner dialog onClick only stops backdrop-click propagation; Esc closes via the shared overlay stack */}
            <div
              role="dialog"
              aria-modal="true"
              aria-labelledby="theme-editor-title"
              class="theme-editor-modal"
              data-testid="theme-editor"
              onClick={(e) => e.stopPropagation()}
              tabIndex={-1}
            >
              <header class="theme-editor-header">
                <h2 id="theme-editor-title">
                  {seed.mode === "edit" ? t("themeEditor.editTheme") : t("themeEditor.newTheme")}
                </h2>
                <button
                  type="button"
                  class="theme-editor-close"
                  aria-label={t("themeEditor.closeEditorAria")}
                  data-testid="theme-editor-cancel"
                  onClick={cancel}
                >
                  ×
                </button>
              </header>

              <div class="theme-editor-body">
                <label class="theme-editor-field">
                  <span>{t("themeEditor.name")}</span>
                  <input
                    type="text"
                    class="theme-editor-name-input"
                    data-testid="theme-editor-name"
                    maxlength={60}
                    value={name()}
                    onInput={(e) => setName(e.currentTarget.value)}
                    placeholder={t("themeEditor.myThemePlaceholder")}
                  />
                </label>

                <fieldset class="theme-editor-group">
                  <legend>{t("themeEditor.base")}</legend>
                  <For each={EDITOR_BASE_KEYS}>{colorRow}</For>
                </fieldset>

                <fieldset class="theme-editor-group">
                  <legend>{t("themeEditor.modes")}</legend>
                  <For each={EDITOR_MODE_KEYS}>{colorRow}</For>
                </fieldset>

                <fieldset class="theme-editor-group">
                  <legend>{t("themeEditor.nickPalette")}</legend>
                  <div class="theme-editor-nick-grid">
                    <For each={EDITOR_NICK_KEYS}>{colorRow}</For>
                  </div>
                </fieldset>

                <label class="theme-editor-field">
                  <span>{t("themeEditor.font")}</span>
                  <select
                    class="theme-editor-font-select"
                    data-testid="theme-editor-font"
                    value={draft().font_family}
                    onInput={(e) => setFont(e.currentTarget.value as ThemeFontFamily)}
                  >
                    <For each={FONT_FAMILIES}>{(f) => <option value={f}>{f}</option>}</For>
                  </select>
                </label>

                <fieldset class="theme-editor-group">
                  <legend>{t("themeEditor.background")}</legend>
                  <Show when={(builtins() ?? []).length > 0}>
                    <div class="theme-editor-field">
                      <span>{t("themeEditor.builtBackgrounds")}</span>
                      <div class="theme-editor-bg-grid" data-testid="theme-editor-bg-builtins">
                        <For each={builtins() ?? []}>
                          {(bg) => (
                            <button
                              type="button"
                              class="theme-editor-bg-swatch"
                              classList={{
                                "theme-editor-bg-swatch--active":
                                  draft().background.builtin === bg.key,
                              }}
                              data-testid={`theme-editor-bg-builtin-${bg.key}`}
                              title={bg.name}
                              aria-label={t("themeEditor.selectBackgroundAria", { name: bg.name })}
                              aria-pressed={draft().background.builtin === bg.key}
                              style={{ "background-image": `url("${bg.path}")` }}
                              onClick={() => selectBuiltin(bg.key)}
                            >
                              <span class="theme-editor-bg-swatch-name">{bg.name}</span>
                            </button>
                          )}
                        </For>
                      </div>
                    </div>
                  </Show>
                  <label class="theme-editor-field">
                    <span>{t("themeEditor.uploadImage")}</span>
                    <input
                      type="file"
                      accept="image/png,image/jpeg,image/gif,image/webp"
                      class="theme-editor-bg-file"
                      data-testid="theme-editor-bg-file"
                      onChange={(e) => {
                        const file = e.currentTarget.files?.[0];
                        if (file) void uploadFrom({ file });
                      }}
                    />
                  </label>
                  <div class="theme-editor-field">
                    <span>{t("themeEditor.imageUrl")}</span>
                    <div class="theme-editor-bg-url-row">
                      <input
                        type="url"
                        class="theme-editor-bg-url-input"
                        data-testid="theme-editor-bg-url"
                        value={bgUrl()}
                        onInput={(e) => setBgUrl(e.currentTarget.value)}
                        placeholder={t("themeEditor.httpsPlaceholder")}
                      />
                      <button
                        type="button"
                        class="theme-editor-action"
                        data-testid="theme-editor-bg-url-apply"
                        disabled={bgUrl().trim() === ""}
                        onClick={() => void uploadFrom({ url: bgUrl().trim() })}
                      >
                        {t("themeEditor.fetch")}
                      </button>
                    </div>
                  </div>
                  <Show
                    when={
                      draft().background.image_id !== null || draft().background.builtin !== null
                    }
                  >
                    <button
                      type="button"
                      class="theme-editor-action"
                      data-testid="theme-editor-bg-clear"
                      onClick={clearBg}
                    >
                      {t("themeEditor.removeBackground")}
                    </button>
                  </Show>
                  <label class="theme-editor-field">
                    <span>
                      {t("themeEditor.opacity", { value: draft().background.opacity.toFixed(2) })}
                    </span>
                    <input
                      type="range"
                      min="0"
                      max="1"
                      step="0.05"
                      class="theme-editor-opacity"
                      data-testid="theme-editor-opacity"
                      value={draft().background.opacity}
                      onInput={(e) => setOpacity(Number(e.currentTarget.value))}
                    />
                  </label>
                </fieldset>
              </div>

              {/* #333 — the save error renders directly ABOVE the save button
                  (was at the modal top, off-screen from the footer on a long
                  editor). So a rejected save — e.g. a duplicate name — is seen
                  right where the operator just tapped. */}
              <Show when={error() !== null}>
                <p class="theme-editor-error" role="alert" data-testid="theme-editor-error">
                  {error()}
                </p>
              </Show>

              <footer class="theme-editor-footer">
                <button
                  type="button"
                  class="theme-editor-action"
                  data-testid="theme-editor-cancel-btn"
                  onClick={cancel}
                >
                  {t("themeEditor.cancel")}
                </button>
                <button
                  type="button"
                  class="theme-editor-action theme-editor-save"
                  data-testid="theme-editor-save"
                  disabled={saving() || name().trim() === ""}
                  onClick={() => void save()}
                >
                  {saving() ? t("themeEditor.saving") : t("themeEditor.save")}
                </button>
              </footer>
            </div>
          </div>
        );
      }}
    </Show>
  );
};

export default ThemeEditor;
