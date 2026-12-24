import { type Component, createSignal, For, onMount, Show } from "solid-js";
import { getPerform, type Network, putPerform } from "./lib/api";
import { token } from "./lib/auth";
import { friendlyError } from "./lib/friendlyError";
import { rich, t } from "./lib/i18n";
import { networks } from "./lib/networks";

// #189 — per-network ON-CONNECT PERFORM LIST sub-page. One block per network
// (mirrors WatchlistsSettings' PresenceNetworkBlock), each loading + saving
// its own list via GET/PUT /networks/:slug/perform.
//
// The list is RAW IRC lines, run SERVER-side at 001 BEFORE the built-in
// NickServ identify and before autojoin — NOT cic slash-commands and NOT
// #385 aliases (the server has no slash interpreter; that's #288, out of
// scope). The help blurb states this plainly so the honesty is in the UI,
// not just the issue. `$nickserv_pass` / `$oper_pass` keep secrets out of
// the text; #885's `$nick` is NOT a secret — it expands to the credential's
// configured nick (not the live one), which is what makes an identify still
// name the account after a collision parked the session on an alt nick.
// `$oper_pass` is WRITE-ONLY: the server returns only whether it is set, never
// the value, and the input is leave-blank-to-keep like a password field.
//
// #124 removed the sibling `$nickserv_pass` INPUT from this page. The VARIABLE
// stays and keeps working — it just expands from the per-network password in
// Settings -> General now. Two editable homes for one secret was the split
// brain #124 cures: the operator repaired one and the other kept driving the
// identify. `$oper_pass` keeps its field here because it is a genuinely
// different secret with no credential column behind it.

const PerformNetworkBlock: Component<{ net: Network }> = (props) => {
  const [listDraft, setListDraft] = createSignal("");
  const [operDraft, setOperDraft] = createSignal("");
  const [operSet, setOperSet] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);
  const [saved, setSaved] = createSignal(false);
  const [busy, setBusy] = createSignal(false);

  // No server broadcast for the perform list — load it on open.
  onMount(() => {
    const bearer = token();
    if (!bearer) return;
    void getPerform(bearer, props.net.slug)
      .then((view) => {
        setListDraft(view.perform_list ?? "");
        setOperSet(view.oper_pass_set);
      })
      .catch((err) => setError(friendlyError(err)));
  });

  const onSave = async (e: Event) => {
    e.preventDefault();
    const bearer = token();
    if (!bearer || busy()) return;
    setError(null);
    setBusy(true);
    try {
      const body: { perform_list?: string; oper_pass?: string } = {
        perform_list: listDraft(),
      };
      // Leave-blank-to-keep: only send the secret when the user typed one, so
      // saving the list alone never disturbs the stored one.
      const oper = operDraft();
      if (oper !== "") body.oper_pass = oper;

      const view = await putPerform(bearer, props.net.slug, body);
      setListDraft(view.perform_list ?? "");
      setOperSet(view.oper_pass_set);
      setOperDraft("");
      setSaved(true);
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div class="watchlists-network" data-testid={`perform-net-${props.net.slug}`}>
      <h5 class="watchlists-network-slug">{props.net.slug}</h5>
      <form onSubmit={(e) => void onSave(e)}>
        <textarea
          class="perform-textarea"
          autocapitalize="none"
          autocorrect="off"
          spellcheck={false}
          placeholder={t("performSettings.rawIrcLinesPlaceholder")}
          value={listDraft()}
          data-testid={`perform-list-${props.net.slug}`}
          onInput={(e) => {
            setListDraft(e.currentTarget.value);
            setSaved(false);
          }}
        />
        <div class="perform-secret">
          <input
            type="password"
            class="perform-secret-input"
            autocapitalize="none"
            autocorrect="off"
            spellcheck={false}
            placeholder={t("performSettings.newOperPasswordPlaceholder")}
            aria-label={t("performSettings.newOperPasswordAria")}
            value={operDraft()}
            data-testid={`perform-oper-${props.net.slug}`}
            onInput={(e) => {
              setOperDraft(e.currentTarget.value);
              setSaved(false);
            }}
          />
          <span class="perform-secret-status" data-testid={`perform-oper-status-${props.net.slug}`}>
            {operSet() ? t("performSettings.operPassSet") : t("performSettings.operPassNot")}
          </span>
        </div>
        <button
          type="submit"
          class="watchlists-add-btn perform-save"
          disabled={busy()}
          data-testid={`perform-save-${props.net.slug}`}
        >
          {t("performSettings.save")}
        </button>
      </form>
      <Show when={saved()}>
        <p class="perform-secret-status" data-testid={`perform-saved-${props.net.slug}`}>
          {t("performSettings.saved")}
        </p>
      </Show>
      <Show when={error()}>
        {(msg) => (
          <p class="watchlists-error" data-testid={`perform-error-${props.net.slug}`}>
            {msg()}
          </p>
        )}
      </Show>
    </div>
  );
};

const PerformSettings: Component<{ onBack: () => void }> = (props) => {
  return (
    <section class="settings-subpage perform-subpage" data-testid="perform-subpage">
      <header class="settings-subpage-header">
        <button
          type="button"
          class="settings-back"
          data-testid="perform-back"
          aria-label={t("performSettings.backSettingsAria")}
          onClick={props.onBack}
        >
          {t("performSettings.back")}
        </button>
        <h3>{t("performSettings.connectCommands")}</h3>
      </header>

      <div class="settings-section" data-testid="perform-section">
        <p class="settings-section-blurb">
          {rich("performSettings.commandsRunAutomatically", {
            rawLine: <strong>{t("performSettings.rawLine")}</strong>,
            not: <strong>{t("performSettings.not")}</strong>,
            msg: <code>{"/msg"}</code>,
            join: <code>{"/join"}</code>,
            alias: <code>{"/alias"}</code>,
            identify: <code>{"PRIVMSG NickServ :IDENTIFY $nickserv_pass"}</code>,
            oper: <code>{"OPER myname $oper_pass"}</code>,
            mode: <code>{"MODE $nick +x"}</code>,
            // These two are twice in the sentence, and an element has only one
            // place: a getter makes a new one each time.
            get nickservPass() {
              return <code>{"$nickserv_pass"}</code>;
            },
            get operPass() {
              return <code>{"$oper_pass"}</code>;
            },
            networkPassword: <strong>{t("performSettings.networkPassword")}</strong>,
            nick: <code>{"$nick"}</code>,
            configured: <strong>{t("performSettings.configured")}</strong>,
            nsIdentify: <code>{"NS IDENTIFY $nick $nickserv_pass"}</code>,
            hash: <code>{"#"}</code>,
          })}
        </p>
        <Show
          when={(networks() ?? []).length > 0}
          fallback={<p class="watchlists-empty">{t("performSettings.noNetworksYet")}</p>}
        >
          <For each={networks() ?? []}>{(net) => <PerformNetworkBlock net={net} />}</For>
        </Show>
      </div>
    </section>
  );
};

export default PerformSettings;
