import { type Component, createSignal, For, onMount, Show } from "solid-js";
import { withAccountPassword } from "./lib/accountPassword";
import {
  confirmTotpEnrollment,
  disableTotp,
  getTotpStatus,
  startTotpEnrollment,
  type TotpEnrollment,
} from "./lib/api";
import { token } from "./lib/auth";
import { copyText } from "./lib/clipboard";
import { errorMessage } from "./lib/friendlyApiError";
import { t } from "./lib/i18n";
import { qrSvgWithLabel } from "./lib/qr";
import PasskeySettings from "./PasskeySettings";

type Props = { onBack: () => void };

const TotpSettings: Component<Props> = (props) => {
  const [enabled, setEnabled] = createSignal<boolean | null>(null);
  const [enrollment, setEnrollment] = createSignal<TotpEnrollment | null>(null);
  const [code, setCode] = createSignal("");
  const [password, setPassword] = createSignal("");
  const [recoveryCodes, setRecoveryCodes] = createSignal<string[]>([]);
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);

  const currentToken = (): string => {
    const value = token();
    if (value === null) throw new Error("missing auth token");
    return value;
  };

  const reportError = (value: unknown): void => {
    setError(errorMessage(value));
  };

  onMount(() => {
    const value = token();
    if (value === null) return;
    void getTotpStatus(value)
      .then((status) => setEnabled(status.enabled))
      .catch(reportError);
  });

  // #1283 — the two account-password consumers in this section go through
  // the pane-wide gate (`lib/accountPassword`), the same one the passkey
  // section below uses. Enrolment re-authenticates because confirming it
  // revokes every other bearer and hands out the recovery codes; disabling
  // always did.
  const gate = { password, setPassword, setBusy, setError };

  const beginEnrollment = async (event: Event): Promise<void> => {
    event.preventDefault();
    await withAccountPassword(gate, async (accountPassword) => {
      setEnrollment(await startTotpEnrollment(currentToken(), accountPassword));
    });
  };

  const confirmEnrollment = async (event: Event): Promise<void> => {
    event.preventDefault();
    const pending = enrollment();
    if (pending === null) return;
    setBusy(true);
    setError(null);
    try {
      const result = await confirmTotpEnrollment(currentToken(), pending.enrollment_token, code());
      setRecoveryCodes(result.recovery_codes);
      setEnrollment(null);
      setEnabled(true);
      setCode("");
    } catch (value) {
      reportError(value);
    } finally {
      setBusy(false);
    }
  };

  const disable = async (event: Event): Promise<void> => {
    event.preventDefault();
    await withAccountPassword(gate, async (accountPassword) => {
      await disableTotp(currentToken(), accountPassword);
      setEnabled(false);
      setRecoveryCodes([]);
    });
  };

  const copyRecoveryCodes = async (): Promise<void> => {
    setError(null);
    try {
      await copyText(recoveryCodes().join("\n"));
    } catch (value) {
      reportError(value);
    }
  };

  return (
    <section class="settings-subpage" data-testid="security-subpage">
      <header class="settings-subpage-header">
        <button
          type="button"
          class="settings-back"
          data-testid="security-back"
          onClick={props.onBack}
        >
          {t("totpSettings.back")}
        </button>
        <h3>{t("totpSettings.security")}</h3>
      </header>

      <div class="settings-section settings-section-card" data-testid="totp-settings">
        <h4 class="settings-section-heading">{t("totpSettings.twoFactorAuthentication")}</h4>

        <Show when={enabled() === false && enrollment() === null && recoveryCodes().length === 0}>
          <p>{t("totpSettings.protectAccountLogin")}</p>
          {/* #1283 — no `required` on the field: the gate in
              `withAccountPassword` is the ONE mechanism that refuses an empty
              password across this pane, and a native constraint here would
              make its arm unreachable in a browser while leaving it live in
              the passkey section. */}
          <form onSubmit={beginEnrollment} data-testid="totp-enable-form">
            <label for="totp-enable-password">{t("totpSettings.accountPassword")}</label>
            <input
              id="totp-enable-password"
              type="password"
              autocomplete="current-password"
              value={password()}
              onInput={(event) => setPassword(event.currentTarget.value)}
            />
            <button type="submit" disabled={busy()}>
              {t("totpSettings.enableTotp")}
            </button>
          </form>
        </Show>

        <Show when={enrollment()} keyed>
          {(pending) => (
            <form onSubmit={confirmEnrollment} data-testid="totp-enrollment-form">
              <p>{t("totpSettings.scanQrCode")}</p>
              <div
                class="qr-frame"
                innerHTML={qrSvgWithLabel(
                  pending.provisioning_uri,
                  t("totpSettings.totpEnrollmentQr"),
                )}
              />
              <label for="totp-manual-key">{t("totpSettings.manualKey")}</label>
              <input id="totp-manual-key" type="text" readonly value={pending.secret} />
              <label for="totp-confirm-code">{t("totpSettings.authenticatorCode")}</label>
              <input
                id="totp-confirm-code"
                type="text"
                inputmode="numeric"
                autocomplete="one-time-code"
                value={code()}
                onInput={(event) => setCode(event.currentTarget.value)}
                required
              />
              <button type="submit" disabled={busy()}>
                {t("totpSettings.confirmEnable")}
              </button>
            </form>
          )}
        </Show>

        <Show when={recoveryCodes().length > 0}>
          <div role="status" data-testid="totp-recovery-codes">
            <p>{t("totpSettings.saveTheseRecovery")}</p>
            <ul>
              <For each={recoveryCodes()}>
                {(recoveryCode) => (
                  <li>
                    <code>{recoveryCode}</code>
                  </li>
                )}
              </For>
            </ul>
            <button type="button" onClick={() => void copyRecoveryCodes()}>
              {t("totpSettings.copyRecoveryCodes")}
            </button>
          </div>
        </Show>

        <Show when={enabled() === true && recoveryCodes().length === 0}>
          <p>{t("totpSettings.totpEnabled")}</p>
          <form onSubmit={disable} data-testid="totp-disable-form">
            <label for="totp-disable-password">{t("totpSettings.accountPassword")}</label>
            <input
              id="totp-disable-password"
              type="password"
              autocomplete="current-password"
              value={password()}
              onInput={(event) => setPassword(event.currentTarget.value)}
            />
            <button type="submit" disabled={busy()}>
              {t("totpSettings.disableTotp")}
            </button>
          </form>
        </Show>

        <Show when={error()}>{(message) => <p role="alert">{message()}</p>}</Show>
      </div>
      <PasskeySettings />
    </section>
  );
};

export default TotpSettings;
