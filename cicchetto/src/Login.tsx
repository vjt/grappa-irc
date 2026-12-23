import { useNavigate } from "@solidjs/router";
import { type Component, createSignal, onCleanup, onMount, Show } from "solid-js";
import { ApiError } from "./lib/api";
import * as auth from "./lib/auth";
import { type CaptchaProvider, mountCaptchaWidget } from "./lib/captcha";
import { CONNECTING_MESSAGES } from "./lib/connectingMessages";
import { severedForFlood } from "./lib/floodSever";
import { errorMessage, friendlyApiError } from "./lib/friendlyApiError";
import { t } from "./lib/i18n";
import { openInstallPage } from "./lib/installPage";
import { classifyLoginIdentifier } from "./lib/loginIdentifier";
import { isStandalonePwa } from "./lib/platform";

// Bare credential form. The walking-skeleton login surface is one card,
// no branding, no "remember me" — the bouncer is single-tenant per
// operator and bearer tokens already persist via localStorage. The form
// reads/writes the auth signal store; route navigation happens here
// (post-resolve) because `useNavigate()` is a hook usable only from
// inside a `<Router>` route component, not from a free module.

type CaptchaChallenge = { provider: CaptchaProvider; siteKey: string };

// #363 — INCOGNITO COPY. The words are in `locales/en/login.ts`; these are the
// rules that they, and every translation of them, must keep.
//
// vjt's rules (confirmed on IRC, applied here):
//   * PROMISE: the session AND its message history are DELETED when the
//     browser closes — no duration, no "everything." (The ~1h server-side
//     linger is only a fallback for when we can't catch the close; it is
//     NOT promised to the user.) Messages ARE stored server-side while the
//     session lives, so "no persistence" / "not stored" would be a lie.
//   * HONEST about what SURVIVES by design, so the copy over-promises in
//     neither direction: uploaded files follow their OWN expiry, NOT the
//     session close — a fresh incognito session SEEDS its upload-TTL pref to
//     the gentle 1h ladder rung server-side (`Visitors.create_anon` →
//     `UserSettings.put_upload_ttl_seconds({:visitor, id}, 3600)`), which the
//     holder can raise to the 72h ladder cap from the drawer with NO server
//     clamp (vjt 2026-07-26); published themes re-home to the house account
//     (#299); the reaped nick stays in the admin audit log; and the peer
//     keeps their own scrollback copy (incognito only ever covers YOUR half).
// The e2e keys off the checkbox's `data-testid`, NOT this text, so the exact
// wording stays vjt's to bless without ever breaking a test.
const INCOGNITO_LABEL = t("login.incognitoDeleteSession");
const INCOGNITO_HINT = t("login.closingBrowserDeletes");

// Codebase audit cic M6 — sub-component captures the challenge prop
// and runs mount inside `onMount` (after the ref-bound div is in the
// DOM, guaranteed by Solid's mount lifecycle). Eliminates the
// createEffect / `<Show>` / module-let `widgetContainer` race where
// the effect could fire before the `<Show>` rendered the captcha
// container, leaving `widgetContainer === undefined` and the captcha
// never mounted. The sub-component's lifetime is bound to its `<Show>`
// branch — when `captcha()` flips back to null the parent unmounts
// the component, triggering its `onCleanup` which tears down the
// widget. No module-let state, no per-effect-run cleanup-token race.
const CaptchaMount: Component<{
  challenge: CaptchaChallenge;
  onSolve: (token: string) => Promise<void>;
  onMountFailure: (err: unknown) => void;
}> = (props) => {
  let widgetContainer: HTMLDivElement | undefined;

  // `local` flags whether onCleanup already fired; if the mount
  // promise resolves AFTER teardown (rapid mount/unmount via captcha
  // signal flip-back) the resolved cleanup is invoked immediately.
  // Same pattern as the pre-fix createEffect-scoped state but now
  // tied to the sub-component's lifetime, which is shorter and more
  // predictable than an effect re-run scope.
  let local = false;
  let cleanup: (() => void) | undefined;

  onMount(() => {
    if (widgetContainer === undefined) {
      // Mount lifecycle guarantees ref is bound before onMount runs;
      // this branch is unreachable in production. Keep the guard so
      // a future refactor that breaks the invariant fails loud.
      props.onMountFailure(new Error("captcha container ref not bound"));
      return;
    }
    mountCaptchaWidget(
      props.challenge.provider,
      widgetContainer,
      props.challenge.siteKey,
      async (token) => {
        await props.onSolve(token);
      },
    )
      .then((c2) => {
        if (local) c2();
        else cleanup = c2;
      })
      .catch(props.onMountFailure);
  });

  onCleanup(() => {
    local = true;
    cleanup?.();
    cleanup = undefined;
  });

  return (
    <div
      ref={(el) => {
        widgetContainer = el;
      }}
      class="captcha-container"
    />
  );
};

function friendlyMessage(err: ApiError): string {
  // U-3 (UD3): delegate to the shared `friendlyApiError` map so every
  // ApiError surface in cic (Login, ComposeBox, future admin error
  // banners) renders the same human copy for the same wire token.
  // The local function name is preserved as a call-site indirection
  // in case future Login-specific copy overrides are needed.
  return friendlyApiError(err);
}

// Type predicate for the captcha_required info envelope. The wire
// shape is `{site_key: String, provider: "turnstile" | "hcaptcha" |
// "disabled"}` (see `AdmissionError` in `lib/api.ts`); narrowing here
// rejects malformed payloads at the boundary instead of leaning on
// unsafe casts deeper in the form.
function isCaptchaInfo(info: unknown): info is { provider: string; site_key: string } {
  if (typeof info !== "object" || info === null) return false;
  const i = info as Record<string, unknown>;
  return typeof i.provider === "string" && typeof i.site_key === "string";
}

const Login: Component = () => {
  const [identifier, setIdentifier] = createSignal("");
  const [password, setPassword] = createSignal("");
  // #152 — login-Advanced realname + ident (both optional, collapsed under
  // the Advanced toggle). #284 moved password OUT to the always-visible main
  // form, so Advanced now holds only these two. Blank = use server defaults
  // (nick for ident, "Grappa Visitor" for realname).
  const [realname, setRealname] = createSignal("");
  const [ident, setIdent] = createSignal("");
  // #363 — incognito (ephemeral) session toggle. Visitor-path only: hidden
  // when the identifier is an email (an account login is never ephemeral;
  // the server also drops the flag on the account path). Threaded through
  // the same `advancedFields` bundle as ident/realname.
  const [incognito, setIncognito] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);
  const [advanced, setAdvanced] = createSignal(false);
  // `connecting` drives the whole-view swap: while an auth.login attempt is
  // in flight the form is replaced by the spinner + reassurance copy. It is
  // NOT the same as "submitting a field" — it's "the one blocking login
  // request is running" (see the honesty note on CONNECTING_MESSAGES).
  const [connecting, setConnecting] = createSignal(false);
  const [msgIndex, setMsgIndex] = createSignal(0);
  const [captcha, setCaptcha] = createSignal<CaptchaChallenge | null>(null);
  const [totpChallenge, setTotpChallenge] = createSignal<string | null>(null);
  // #728 — why the passkey second factor didn't complete, carried over from
  // `auth.login` so the TOTP form can explain itself. `null` = no passkey was
  // attempted (an ordinary TOTP account).
  const [passkeyFallback, setPasskeyFallback] = createSignal<string | null>(null);
  const [totpCode, setTotpCode] = createSignal("");
  const [recoveryMode, setRecoveryMode] = createSignal(false);
  const [recoveryCode, setRecoveryCode] = createSignal("");
  const navigate = useNavigate();

  // Cosmetic reassurance rotation. There is no server progress stream to
  // subscribe to — login is one blocking request — so this timer just walks
  // the copy forward so the user sees motion. Capped at the last line (no
  // wrap) so it settles rather than looping forever. Cleared on leave +
  // on unmount so no timer survives the connecting state.
  let rotationTimer: ReturnType<typeof setInterval> | undefined;
  const startRotation = (): void => {
    // Defensive: never leave a prior interval orphaned if start is called
    // twice without an intervening stop.
    stopRotation();
    setMsgIndex(0);
    rotationTimer = setInterval(() => {
      setMsgIndex((i) => Math.min(i + 1, CONNECTING_MESSAGES.length - 1));
    }, 1200);
  };
  const stopRotation = (): void => {
    if (rotationTimer !== undefined) {
      clearInterval(rotationTimer);
      rotationTimer = undefined;
    }
  };
  onCleanup(stopRotation);

  const handleError = (err: unknown): void => {
    if (err instanceof ApiError) {
      if (err.code === "captcha_required" && isCaptchaInfo(err.info)) {
        const provider = err.info.provider;
        if (provider === "turnstile" || provider === "hcaptcha") {
          setCaptcha({ provider, siteKey: err.info.site_key });
          return;
        }
        // provider === "disabled" (operator demanded captcha but wired
        // no provider) — fall through to the friendlyMessage arm so
        // the user sees a generic "verification unavailable" copy
        // instead of the raw wire token.
      }
      setError(friendlyMessage(err));
    } else {
      setError(err instanceof Error ? err.message : t("login.loginFailed"));
    }
  };

  // #727 — ONE in-flight latch for EVERY login flow this card offers.
  //
  // `connecting()` is not merely a spinner: the `<Show>` below swaps the form
  // out for the connecting view, which is what makes a second click
  // impossible. The password submit had it; the passkey and recovery-code
  // doors did not, and neither button was ever disabled, so on a slow link
  // the user got zero feedback and clicked again — sending a SECOND
  // `POST /auth/passkeys/recover` with the same one-shot code. One request
  // consumes it and navigates; the other comes back `invalid_two_factor` and
  // books a hit in the server's `passkey_recovery` throttle window. An
  // impatient double-click cost a recovery code AND a slice of the lockout
  // budget. On the passkey button, the second ceremony is rejected outright
  // by the browser ("A request is already pending").
  //
  // `run` returns whether the flow is DONE (navigate) or has handed off to
  // another view on this card (the TOTP challenge — revert the latch, stay).
  // Written as one helper rather than a fourth copy of the same
  // try/stopRotation/handleError tail: the two copies that existed were
  // already drifting.
  const underConnecting = async (run: () => Promise<boolean>): Promise<void> => {
    setError(null);
    setConnecting(true);
    startRotation();
    try {
      const navigateAway = await run();
      // Stop the cosmetic rotation before we leave — navigation unmounts
      // Login (onCleanup would catch it too), but being explicit means a
      // future route guard that bounces back to /login without unmounting
      // can't leave the interval running.
      stopRotation();
      if (!navigateAway) {
        setConnecting(false);
        return;
      }
      navigate("/", { replace: true });
    } catch (err) {
      setConnecting(false);
      stopRotation();
      handleError(err);
    }
  };

  // Shared tail for both the plain submit and the captcha-solve retry.
  const attemptLogin = async (
    id: string,
    pwd: string | null,
    captchaToken?: string,
  ): Promise<void> =>
    underConnecting(async () => {
      // #152 — thread login-Advanced ident/realname through the same
      // boundary. Blank fields are omitted downstream (auth.login), so a
      // guest/plain login stays a minimal request. Named `advancedFields`
      // (not `advanced`) so it doesn't shadow the `advanced()` toggle
      // signal accessor in this scope.
      const advancedFields = { ident: ident(), realname: realname(), incognito: incognito() };
      const result = await auth.login(id, pwd, captchaToken, advancedFields);
      if (result.kind === "totp") {
        setTotpChallenge(result.challengeToken);
        // #728 — a passkey second factor that failed hands its reason over
        // with the challenge. Without it the prompt just vanishes and a bare
        // 2FA form appears, which reads as "my passkey has stopped working".
        setPasskeyFallback(result.passkeyError === null ? null : errorMessage(result.passkeyError));
        setPassword("");
        return false;
      }
      return true;
    });

  const handleCaptchaSolve = async (token: string): Promise<void> => {
    // By the time the captcha is solved the identifier has already been
    // sanitized by the first submit, so it's safe to pass through verbatim.
    const pwd = password();
    setCaptcha(null);
    await attemptLogin(identifier(), pwd === "" ? null : pwd, token);
  };

  const handleCaptchaMountFailure = (err: unknown): void => {
    // CDN blocked, network error, or provider script failed to load —
    // surface a user-actionable toast and revert to the form so the user
    // can retry once they unblock the CDN.
    console.warn("[captcha] mount failed:", err);
    setCaptcha(null);
    setConnecting(false);
    stopRotation();
    setError(t("login.captchaUnavailableDisable"));
  };

  const onSubmit = async (e: Event): Promise<void> => {
    e.preventDefault();
    setError(null);

    // #204 — validate ON SUBMIT (vjt override), never as-typed. The field
    // is dual-purpose: "@" present → email branch, else nick branch. An
    // invalid value surfaces foolproof inline copy instead of letting the
    // server 400 with a raw `malformed_nick`.
    const raw = identifier();
    const classified = classifyLoginIdentifier(raw);
    if (classified.kind === "invalid") {
      setError(raw.includes("@") ? t("login.doesntLookLike") : t("login.pleasePickValid"));
      return;
    }

    // Reflect the sanitized value back into the field so the user SEES the
    // correction before the request fires (`my nick` → `my_nick`).
    setIdentifier(classified.value);
    const pwd = password();
    await attemptLogin(classified.value, pwd === "" ? null : pwd);
  };

  const onTotpSubmit = async (e: Event): Promise<void> => {
    e.preventDefault();
    const challenge = totpChallenge();
    if (challenge === null) return;

    await underConnecting(async () => {
      await auth.verifyTotp(challenge, totpCode());
      return true;
    });
  };

  const passkeyIdentifier = (): string | null => {
    const classified = classifyLoginIdentifier(identifier());
    if (classified.kind === "invalid") {
      setError(t("login.enterAccountName"));
      return null;
    }
    setIdentifier(classified.value);
    return classified.value;
  };

  const onPasskeyLogin = async (): Promise<void> => {
    const id = passkeyIdentifier();
    if (id === null) return;
    await underConnecting(async () => {
      await auth.loginWithPasskey(id);
      return true;
    });
  };

  const onRecoveryLogin = async (): Promise<void> => {
    const id = passkeyIdentifier();
    if (id === null) return;
    // #724 — this validation used to be a `required` attribute on the input.
    // That attribute enlisted the field in the CREDENTIAL form's constraint
    // validation, so an abandoned recovery field blocked an ordinary login.
    // The recovery flow validates its own input instead.
    const code = recoveryCode();
    if (code === "") {
      setError(t("login.enterRecoveryCode"));
      return;
    }
    await underConnecting(async () => {
      await auth.loginWithRecoveryCode(id, code);
      return true;
    });
  };

  // #724 — the recovery field sits inside the credential form (that is where
  // the toggle that reveals it lives, and moving it below Connect would put
  // it after the Advanced disclosure). It must not, however, reach that
  // form's submission: Enter here used to implicitly submit the enclosing
  // form, running `onSubmit` — the PASSWORD login — and never sending the
  // code. Swallow the implicit submission and run the flow the user asked for.
  const onRecoveryKeyDown = (event: KeyboardEvent): void => {
    if (event.key !== "Enter") return;
    event.preventDefault();
    void onRecoveryLogin();
  };

  let nickInput: HTMLInputElement | undefined;
  onMount(() => {
    // Nick-first: focus the one field the minimal view shows.
    nickInput?.focus();
  });

  const Brand = () => (
    <div class="login-brand">
      <span class="login-brand-irc">IRC</span>
      <span class="login-brand-cic">cicchetto</span>
    </div>
  );

  return (
    <main class="login">
      {/* Matrix-rain backdrop — pure CSS app chrome behind the card. Dim,
          reduced-motion-safe (freezes to a static grid). Not scrollback
          media, so the IRC-text-only invariant is untouched. Sits OUTSIDE
          `.login-scroll` so it stays pinned to the viewport while the card
          scrolls (the Advanced disclosure can grow taller than a short
          viewport — see `.login-scroll` in default.css). The child is the
          mid drift layer: each drift layer needs a box of its own to slide
          (issue 2647), and the element itself holds the static glow. */}
      <div class="login-matrix" aria-hidden="true">
        <div class="login-matrix-mid" />
      </div>

      {/* Scroll container: keeps the whole card (esp. Connect + the Advanced
          fields) reachable when it overflows a short viewport. */}
      <div class="login-scroll">
        {/* #630 — inbound-flood web-session sever banner. Latched by
            floodSever.ts when the server severs this web session for flooding
            (the sever revokes the bearer + closes the socket, which bounces
            the user back here). A DEDICATED banner above the login card —
            distinct from the authed shell's generic ErrorBanners stack — so
            the user knows WHY they were disconnected. Cleared on the next
            successful login (auth.ts setToken). */}
        <Show when={severedForFlood()}>
          <div class="login-flood-banner" role="alert" data-testid="login-flood-banner">
            {t("login.wereDisconnectedSending")}
          </div>
        </Show>
        <Show
          when={connecting()}
          fallback={
            <Show
              when={totpChallenge()}
              keyed
              fallback={
                <form class="login-form" onSubmit={onSubmit}>
                  <Brand />
                  <label for="login-identifier">{t("login.nickEmail")}</label>
                  <input
                    ref={(el) => {
                      nickInput = el;
                    }}
                    id="login-identifier"
                    type="text"
                    autocomplete="username"
                    autocapitalize="none"
                    autocorrect="off"
                    spellcheck={false}
                    value={identifier()}
                    onInput={(e) => setIdentifier(e.currentTarget.value)}
                    required
                  />

                  {/* #284 — password lives on the MAIN form, always visible and
                labelled optional (supersedes the password-behind-Advanced
                layout). Empty → anonymous/guest login; non-empty is fired to
                NickServ as an IDENTIFY at numeric 001. That server path
                already exists for fresh visitors (visitors/login.ex →
                session_plan.with_login_identify → auth_fsm.maybe_nickserv_identify),
                so prompting up-front wastes nothing: no login branch ever
                drops the password. */}
                  <label for="login-password">{t("login.passwordOptional")}</label>
                  <input
                    id="login-password"
                    type="password"
                    autocomplete="current-password"
                    value={password()}
                    onInput={(e) => setPassword(e.currentTarget.value)}
                  />
                  <p class="login-advanced-hint">{t("login.leaveBlankJoin")}</p>

                  {/* Advanced toggle sits BETWEEN the password and Connect (vjt
                layout fix). Real button + aria-expanded + conditional render
                (not display:none) so a11y + tests see the truth.

                #1322 — the alternate-auth entry points (passkey / recovery
                code) moved INSIDE the disclosure, one per row, superseding
                #442's shared row. #442 crammed them onto this row because on
                1024x900 with Advanced open the card was 875px of a 900px
                viewport — 25px of slack, less than one 44px tap target — so a
                stacked row pushed Connect off-screen. vjt relaxed that height
                constraint ("va bene allentare l'altezza"): with Advanced OPEN
                a scroll is now acceptable and
                login-advanced-scroll-reachability asserts REACHABILITY there.
                The collapsed view, which is what most logins ever see, gets
                strictly shorter — this row sheds two buttons — and keeps the
                no-scroll assertion.

                The toggle stays alone in this row rather than moving to the
                bare form column: a one-child flex row preserves its
                content-width box exactly, so issue204's position assertions
                and the iPhone tap-target geometry are untouched by a change
                that is about the OTHER two buttons. */}
                  <div class="login-alt-auth-row">
                    <button
                      type="button"
                      class="login-quiet-button login-advanced-toggle"
                      aria-expanded={advanced() ? "true" : "false"}
                      aria-controls="login-advanced"
                      onClick={() => setAdvanced((v) => !v)}
                    >
                      {advanced() ? t("login.advanced") : t("login.advanced2")}
                    </button>
                  </div>
                  <Show when={advanced()}>
                    <div id="login-advanced" class="login-advanced">
                      {/* #152 — realname + ident, optional. Blank = server
                    defaults (nick for ident, "Grappa Visitor" for
                    realname). ident is the `user` slot of nick!user@host. */}
                      <label for="login-realname">{t("login.realName")}</label>
                      <input
                        id="login-realname"
                        type="text"
                        autocomplete="off"
                        autocapitalize="none"
                        autocorrect="off"
                        spellcheck={false}
                        value={realname()}
                        onInput={(e) => setRealname(e.currentTarget.value)}
                      />

                      <label for="login-ident">{t("login.ident")}</label>
                      <input
                        id="login-ident"
                        type="text"
                        autocomplete="off"
                        autocapitalize="none"
                        autocorrect="off"
                        spellcheck={false}
                        value={ident()}
                        onInput={(e) => setIdent(e.currentTarget.value)}
                      />
                      <p class="login-advanced-hint">{t("login.realNameIdent")}</p>

                      {/* #363 — incognito (ephemeral) session. Visitor-path only:
                    hidden when the identifier is an email (an account login is
                    never ephemeral; the server also drops the flag there).
                    The e2e keys off data-testid. */}
                      <Show when={!identifier().includes("@")}>
                        <label class="login-incognito" for="login-incognito">
                          <input
                            id="login-incognito"
                            type="checkbox"
                            data-testid="login-incognito"
                            checked={incognito()}
                            onChange={(e) => setIncognito(e.currentTarget.checked)}
                          />
                          <span class="login-incognito-label">{INCOGNITO_LABEL}</span>
                        </label>
                        <p class="login-advanced-hint" data-testid="login-incognito-hint">
                          {INCOGNITO_HINT}
                        </p>
                      </Show>

                      {/* #1322 — the alternate doors, last in the panel and so
                      adjacent to Connect: they are ACTIONS ("another way to
                      sign in"), not identity fields like realname/ident, and
                      grouping them with the button that signs you in reads
                      better than burying them above the optional fields.
                      `.login-advanced` is a flex COLUMN, so one per row needs
                      no rule of its own. Own class, never
                      login-advanced-toggle — that one is a selector contract
                      the e2e clicks as a strict single match (issue281). */}
                      <button
                        type="button"
                        class="login-quiet-button login-alt-auth"
                        onClick={() => void onPasskeyLogin()}
                      >
                        {t("login.passkey")}
                      </button>
                      <button
                        type="button"
                        class="login-quiet-button login-alt-auth"
                        onClick={() => setRecoveryMode((value) => !value)}
                      >
                        {t("login.recoveryCode")}
                      </button>
                      {/* #724 — the field still renders inside the credential
                      form, so Enter here still reaches that form's implicit
                      submission and `onRecoveryKeyDown` must still swallow it.
                      Moving it into the disclosure changes its POSITION, not
                      its enclosing form; the handler is unchanged and the
                      contract is re-pinned in Login.test.tsx + the e2e. */}
                      <Show when={recoveryMode()}>
                        <div>
                          <label for="login-recovery-code">{t("login.recoveryCode")}</label>
                          <input
                            id="login-recovery-code"
                            type="text"
                            autocomplete="one-time-code"
                            value={recoveryCode()}
                            onInput={(event) => setRecoveryCode(event.currentTarget.value)}
                            onKeyDown={onRecoveryKeyDown}
                          />
                          <button
                            type="button"
                            class="login-connect"
                            onClick={() => void onRecoveryLogin()}
                          >
                            {t("login.recoverAccount")}
                          </button>
                        </div>
                      </Show>
                    </div>
                  </Show>

                  <button type="submit" class="login-connect" disabled={connecting()}>
                    {t("login.connect")}
                  </button>

                  <Show when={captcha()} keyed>
                    {(c) => (
                      <CaptchaMount
                        challenge={c}
                        onSolve={handleCaptchaSolve}
                        onMountFailure={handleCaptchaMountFailure}
                      />
                    )}
                  </Show>
                  <Show when={error()}>
                    {(msg) => (
                      <p role="alert" class="login-error">
                        {msg()}
                      </p>
                    )}
                  </Show>

                  {/* Issue 2778 — always here in a browser tab, whatever
                      `cic.installChoice` says. Last, so that it moves neither
                      Connect nor an error out of a low viewport. Not in the
                      second factor's form: that step is short-lived and the
                      installed app starts its login again; Back leads here. */}
                  <Show when={!isStandalonePwa()}>
                    <button
                      type="button"
                      class="login-quiet-button"
                      onClick={(e) => openInstallPage(e.currentTarget)}
                    >
                      {t("install.installApp")}
                    </button>
                  </Show>
                </form>
              }
            >
              {(_challenge) => (
                <form class="login-form" onSubmit={onTotpSubmit} data-testid="totp-login-form">
                  <Brand />
                  <h2>{t("login.twoFactorAuthentication")}</h2>
                  {/* #728 — never let the passkey prompt vanish without a
                      word. Every ceremony failure (cancel, wrong
                      authenticator, a 401 on the assertion, a network error)
                      lands the user here; without this line they cannot tell
                      a dismissed sheet from a broken credential. */}
                  <Show when={passkeyFallback()}>
                    {(reason) => (
                      <p class="login-advanced-hint" data-testid="totp-passkey-fallback">
                        {t("login.passkeySignDidnt", { reason: reason() })}
                      </p>
                    )}
                  </Show>
                  <label for="login-totp-code">{t("login.authenticatorRecoveryCode")}</label>
                  <input
                    id="login-totp-code"
                    type="text"
                    inputmode="numeric"
                    autocomplete="one-time-code"
                    autocapitalize="none"
                    value={totpCode()}
                    onInput={(e) => setTotpCode(e.currentTarget.value)}
                    required
                    autofocus
                  />
                  <button type="submit" class="login-connect">
                    {t("login.verify")}
                  </button>
                  <button
                    type="button"
                    class="login-quiet-button login-advanced-toggle"
                    onClick={() => {
                      setTotpChallenge(null);
                      setTotpCode("");
                      setError(null);
                      setPasskeyFallback(null);
                    }}
                  >
                    {t("login.back")}
                  </button>
                  <Show when={error()}>
                    {(msg) => (
                      <p role="alert" class="login-error">
                        {msg()}
                      </p>
                    )}
                  </Show>
                </form>
              )}
            </Show>
          }
        >
          {/* Connecting view — replaces the form in place. Spinner + rotating
            cosmetic reassurance copy (NOT real server phases). */}
          <div
            class="login-connecting"
            data-testid="login-connecting"
            role="status"
            aria-live="polite"
          >
            <Brand />
            <div class="login-spinner" aria-hidden="true" />
            <p class="login-connecting-msg">{CONNECTING_MESSAGES[msgIndex()]}</p>
          </div>
        </Show>
      </div>
    </main>
  );
};

export default Login;
