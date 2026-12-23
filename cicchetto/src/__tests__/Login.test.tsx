import { Route, Router } from "@solidjs/router";
import { fireEvent, render, screen, waitFor } from "@solidjs/testing-library";
import { afterEach, describe, expect, it, vi } from "vitest";
import Login from "../Login";
import { ApiError } from "../lib/api";
import { closeInstallPage, installPageOpen } from "../lib/installPage";
import {
  resetPlatformStubs,
  stubMatchMedia,
  stubNavigatorStandalone,
} from "./helpers/platformStubs";

// `auth.login` is the boundary the form drives — mock it instead of the
// raw HTTP layer so the form test stays focused on form behavior, not
// transport. The auth-store ⇄ api wiring is covered separately in
// auth.test.ts.
// #736 — the factory MUST declare every auth function `Login.tsx` reaches.
// It used to omit `loginWithPasskey`/`loginWithRecoveryCode` (the #442
// alternate-auth row), so the first click on either button raised
// `TypeError: … is not a function` instead of a meaningful assertion — the
// whole passkey surface was untestable from here.
vi.mock("../lib/auth", () => ({
  login: vi.fn(),
  verifyTotp: vi.fn(),
  loginWithPasskey: vi.fn(),
  loginWithRecoveryCode: vi.fn(),
  logout: vi.fn(),
  token: vi.fn(() => null),
  isAuthenticated: vi.fn(() => false),
  setToken: vi.fn(),
}));

vi.mock("../lib/captcha", () => ({
  mountCaptchaWidget: vi.fn(),
}));

import * as auth from "../lib/auth";
import { mountCaptchaWidget } from "../lib/captcha";

const renderLogin = () =>
  render(() => (
    <Router>
      <Route path="/" component={() => <Login />} />
    </Router>
  ));

// #284 — the Advanced section now holds ONLY realname + ident (password
// moved out to the always-visible main form). Every test that needs
// realname/ident must open Advanced first. Centralize the interaction so a
// label/aria change updates one place.
const openAdvanced = () => fireEvent.click(screen.getByRole("button", { name: /advanced/i }));

const nickField = () => screen.getByLabelText(/nick or email/i);
const connectBtn = () => screen.getByRole("button", { name: /connect|log in/i });

afterEach(() => {
  vi.clearAllMocks();
});

describe("Login — #284 main-form view (password always visible, optional)", () => {
  it("shows nick + password + Connect + Advanced toggle by default", () => {
    renderLogin();
    expect(nickField()).toBeInTheDocument();
    expect(connectBtn()).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /advanced/i })).toBeInTheDocument();
    // #284 — password is ALWAYS on the main form now (not behind Advanced).
    expect(screen.getByLabelText(/password/i)).toBeInTheDocument();
    // realname + ident stay collapsed away in the minimal view (conditional
    // render, not display:none — absent from the DOM, not just hidden).
    expect(screen.queryByLabelText(/real name/i)).toBeNull();
    expect(screen.queryByLabelText(/^ident$/i)).toBeNull();
  });

  it("labels the always-visible password field as optional (#284)", () => {
    renderLogin();
    // The password input's accessible name carries the "optional" marker so
    // it is unambiguous a guest login needs no password.
    expect(screen.getByLabelText(/password.*optional/i)).toBeInTheDocument();
  });

  it("keeps the big IRC branding wordmark visible", () => {
    renderLogin();
    // vjt: "IRC" must be visible, big letters — not only "cicchetto".
    expect(screen.getByText(/^IRC$/)).toBeInTheDocument();
  });

  it("reveals realname + ident (NOT password) when Advanced is expanded (#284)", () => {
    renderLogin();
    expect(screen.queryByLabelText(/real name/i)).toBeNull();
    expect(screen.queryByLabelText(/^ident$/i)).toBeNull();
    openAdvanced();
    expect(screen.getByLabelText(/real name/i)).toBeInTheDocument();
    expect(screen.getByLabelText(/^ident$/i)).toBeInTheDocument();
    // Password is NOT duplicated into Advanced — it lives on the main form.
    expect(screen.getByLabelText(/password/i)).toBeInTheDocument();
  });

  it("marks the Advanced toggle's expanded state via aria-expanded", () => {
    renderLogin();
    const toggle = screen.getByRole("button", { name: /advanced/i });
    expect(toggle).toHaveAttribute("aria-expanded", "false");
    fireEvent.click(toggle);
    expect(toggle).toHaveAttribute("aria-expanded", "true");
  });

  it("places the Advanced toggle BETWEEN the nick input and the Connect button (vjt layout fix)", () => {
    renderLogin();
    const nick = nickField();
    const toggle = screen.getByRole("button", { name: /advanced/i });
    const connect = connectBtn();
    // DOM order: nick → Advanced → Connect. Node.compareDocumentPosition
    // returns DOCUMENT_POSITION_FOLLOWING (4) when the argument follows.
    expect(nick.compareDocumentPosition(toggle) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(toggle.compareDocumentPosition(connect) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });
});

describe("Login — #204 on-submit nick sanitization", () => {
  it("substitutes spaces with underscores and submits the sanitized nick", async () => {
    vi.mocked(auth.login).mockResolvedValue({ kind: "authenticated" });
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "my nick" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      // No "@" → nick branch → `my nick` becomes `my_nick` at submit time.
      // No password (Advanced collapsed) → null. #152: the 4th arg is the
      // login-Advanced ident/realname bundle (both blank when the toggle
      // is collapsed), the 3rd is the captcha token (undefined here).
      expect(auth.login).toHaveBeenCalledWith("my_nick", null, undefined, {
        ident: "",
        realname: "",
        incognito: false,
      });
    });
  });

  it("rewrites the visible field to the sanitized value so the user sees the correction", async () => {
    // On a FAILED login the form comes back — and it must show the
    // sanitized value (`my nick` → `my_nick`), proving the correction was
    // reflected into the field, not just into the submitted payload.
    vi.mocked(auth.login).mockRejectedValue(new ApiError(401, "invalid_credentials"));
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "my nick" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toBeInTheDocument();
    });
    expect((nickField() as HTMLInputElement).value).toBe("my_nick");
  });

  it("submits the password entered on the main form (#284, no Advanced needed)", async () => {
    vi.mocked(auth.login).mockResolvedValue({ kind: "authenticated" });
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    // No openAdvanced() — the password is right there on the main form.
    fireEvent.input(screen.getByLabelText(/password/i), { target: { value: "secret" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(auth.login).toHaveBeenCalledWith("alice", "secret", undefined, {
        ident: "",
        realname: "",
        incognito: false,
      });
    });
  });

  it("submits login-Advanced realname + ident (#152)", async () => {
    vi.mocked(auth.login).mockResolvedValue({ kind: "authenticated" });
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    openAdvanced();
    fireEvent.input(screen.getByLabelText(/real name/i), { target: { value: "Alice L" } });
    fireEvent.input(screen.getByLabelText(/^ident$/i), { target: { value: "~grp" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(auth.login).toHaveBeenCalledWith("alice", null, undefined, {
        ident: "~grp",
        realname: "Alice L",
        incognito: false,
      });
    });
  });

  it("#363 shows the incognito checkbox inside Advanced for a nick login", () => {
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "ghost" } });
    openAdvanced();
    expect(screen.getByTestId("login-incognito")).toBeInTheDocument();
  });

  it("#363 submits incognito: true when the box is checked", async () => {
    vi.mocked(auth.login).mockResolvedValue({ kind: "authenticated" });
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "ghost" } });
    openAdvanced();
    fireEvent.click(screen.getByTestId("login-incognito"));
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(auth.login).toHaveBeenCalledWith("ghost", null, undefined, {
        ident: "",
        realname: "",
        incognito: true,
      });
    });
  });

  it("#363 hides the incognito checkbox when the identifier is an email (account login)", () => {
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice@example.com" } });
    openAdvanced();
    expect(screen.queryByTestId("login-incognito")).not.toBeInTheDocument();
  });

  it("rejects an illegal nick inline WITHOUT calling auth.login", async () => {
    renderLogin();
    // Leading digit is illegal server-side (@nick_regex first-char rule).
    fireEvent.input(nickField(), { target: { value: "123abc" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/nickname/i);
    });
    expect(auth.login).not.toHaveBeenCalled();
  });

  it("treats an @-bearing value as an email and submits it verbatim", async () => {
    vi.mocked(auth.login).mockResolvedValue({ kind: "authenticated" });
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice@example.com" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      // Email branch: no nick stripping — the "@"/"." survive.
      expect(auth.login).toHaveBeenCalledWith("alice@example.com", null, undefined, {
        ident: "",
        realname: "",
        incognito: false,
      });
    });
  });

  it("rejects a malformed email inline WITHOUT calling auth.login", async () => {
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice@localhost" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/email/i);
    });
    expect(auth.login).not.toHaveBeenCalled();
  });
});

describe("Login — #204 connecting feedback", () => {
  it("replaces the form with a spinner + connecting copy while the request is in flight", async () => {
    // A never-resolving login keeps the form in the connecting state so we
    // can observe the spinner + the anchor reassurance line.
    vi.mocked(auth.login).mockReturnValue(
      new Promise<Awaited<ReturnType<typeof auth.login>>>(() => {}),
    );
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByTestId("login-connecting")).toBeInTheDocument();
    });
    expect(screen.getByText(/connecting to IRC/i)).toBeInTheDocument();
    // The form controls are gone while connecting.
    expect(screen.queryByLabelText(/nick or email/i)).toBeNull();
  });

  it("reverts to the form (with the error) when the request fails", async () => {
    vi.mocked(auth.login).mockRejectedValue(new ApiError(401, "invalid_credentials"));
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/invalid name or password/i);
    });
    // Back to the form — the nick field is visible again.
    expect(nickField()).toBeInTheDocument();
    expect(screen.queryByTestId("login-connecting")).toBeNull();
  });
});

describe("Login — TOTP", () => {
  it("asks for second factor, then verifies the challenge", async () => {
    vi.mocked(auth.login).mockResolvedValue({
      kind: "totp",
      challengeToken: "challenge-123",
      passkeyError: null,
    });
    vi.mocked(auth.verifyTotp).mockResolvedValue(undefined);
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice@example.com" } });
    fireEvent.input(screen.getByLabelText(/password/i), { target: { value: "secret" } });
    fireEvent.click(connectBtn());

    const code = await screen.findByLabelText(/authenticator or recovery code/i);
    expect(auth.verifyTotp).not.toHaveBeenCalled();
    fireEvent.input(code, { target: { value: "123456" } });
    fireEvent.click(screen.getByRole("button", { name: /verify/i }));

    await waitFor(() => {
      expect(auth.verifyTotp).toHaveBeenCalledWith("challenge-123", "123456");
    });
  });
});

// #736 — the #442 alternate-auth row (Passkey / Recovery code) shipped
// untested, and the mock above made testing it impossible. Both buttons
// share `passkeyIdentifier()`, which classifies the SAME field the main
// form submits — so the sanitization the Connect path is pinned for must
// hold here too, and an empty field must stop before the ceremony rather
// than firing a request for the identifier "".
const passkeyBtn = () => screen.getByRole("button", { name: "Passkey" });
const recoveryBtn = () => screen.getByRole("button", { name: "Recovery code" });

describe("Login — #1322 the alternate doors live inside Advanced", () => {
  it("keeps Passkey and Recovery code out of the collapsed view", () => {
    renderLogin();
    expect(screen.queryByRole("button", { name: "Passkey" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Recovery code" })).toBeNull();

    openAdvanced();

    expect(passkeyBtn()).toBeInTheDocument();
    expect(recoveryBtn()).toBeInTheDocument();
  });

  it("puts both doors inside the disclosure the toggle controls", () => {
    // The toggle names its panel via aria-controls; containment in THAT
    // element is what makes the collapse above structural rather than a
    // coincidence of render order.
    renderLogin();
    openAdvanced();

    const panel = document.getElementById("login-advanced");
    expect(panel).not.toBeNull();
    expect(panel?.contains(passkeyBtn())).toBe(true);
    expect(panel?.contains(recoveryBtn())).toBe(true);
  });

  it("puts the revealed recovery field inside the disclosure too (#724 position)", () => {
    // #724's swallow of the implicit submit is asserted below; this pins the
    // POSITION that re-verification is about — the field must not escape the
    // panel when Recovery code is clicked from inside it.
    renderLogin();
    openAdvanced();
    fireEvent.click(recoveryBtn());

    const panel = document.getElementById("login-advanced");
    expect(panel?.contains(screen.getByLabelText(/^recovery code$/i))).toBe(true);
  });
});

describe("Login — #442 alternate auth (passkey / recovery code)", () => {
  it("signs in with the SANITIZED identifier when Passkey is clicked", async () => {
    vi.mocked(auth.loginWithPasskey).mockResolvedValue(undefined);
    renderLogin();
    openAdvanced();
    fireEvent.input(nickField(), { target: { value: "my nick" } });
    fireEvent.click(passkeyBtn());
    await waitFor(() => {
      expect(auth.loginWithPasskey).toHaveBeenCalledWith("my_nick");
    });
    // #727 — a succeeding ceremony now holds the connecting view and leaves,
    // exactly like Connect, so the form is gone by here. The
    // correction-is-visible half of this contract is asserted on the FAILURE
    // path below, which is where the user still has a form to read.
    expect(screen.getByTestId("login-connecting")).toBeInTheDocument();
  });

  it("refuses to start the ceremony with an empty identifier", async () => {
    renderLogin();
    openAdvanced();
    fireEvent.click(passkeyBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/account name or email first/i);
    });
    expect(auth.loginWithPasskey).not.toHaveBeenCalled();
  });

  it("shows the cancellation reason and keeps the form when the ceremony fails", async () => {
    // A dismissed WebAuthn prompt rejects with a plain Error, not an
    // ApiError — the non-ApiError arm of handleError must surface its
    // message instead of the generic "login_failed".
    vi.mocked(auth.loginWithPasskey).mockRejectedValue(
      new Error("Passkey authentication cancelled"),
    );
    renderLogin();
    openAdvanced();
    fireEvent.input(nickField(), { target: { value: "my nick" } });
    fireEvent.click(passkeyBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/passkey authentication cancelled/i);
    });
    expect(nickField()).toBeInTheDocument();
    // Same correction-is-visible contract as the Connect path: the field the
    // user comes back to shows what was actually sent.
    expect((nickField() as HTMLInputElement).value).toBe("my_nick");
  });

  it("renders friendly copy for an ApiError from the ceremony", async () => {
    vi.mocked(auth.loginWithPasskey).mockRejectedValue(new ApiError(401, "invalid_credentials"));
    renderLogin();
    openAdvanced();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(passkeyBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/invalid name or password/i);
    });
  });

  // #727 — `onSubmit` swaps in the connecting view while the password login
  // is in flight; its two siblings did not, and neither button was ever
  // disabled. Both are fired as `void`, so the user got zero feedback and a
  // second click went straight through.
  describe("#727 the alternative doors share the in-flight latch", () => {
    const pending = <T,>(): Promise<T> => new Promise<T>(() => {});

    it("a double click on Recover account spends the one-shot code once", async () => {
      // Two `POST /auth/passkeys/recover` with the SAME code: one consumes
      // it and navigates, the other returns `invalid_two_factor` AND books a
      // hit in the server's `passkey_recovery` throttle window (10 failures /
      // 15 min). One impatient double-click burns a recovery code and a slice
      // of the lockout budget.
      vi.mocked(auth.loginWithRecoveryCode).mockReturnValue(pending<void>());
      renderLogin();
      openAdvanced();
      fireEvent.input(nickField(), { target: { value: "alice" } });
      fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
      fireEvent.input(screen.getByLabelText(/^recovery code$/i), {
        target: { value: "abcd-1234" },
      });

      const recover = screen.getByRole("button", { name: /recover account/i });
      fireEvent.click(recover);
      fireEvent.click(recover);

      expect(auth.loginWithRecoveryCode).toHaveBeenCalledTimes(1);
      expect(screen.getByTestId("login-connecting")).toBeInTheDocument();
    });

    it("a double click on Passkey starts one ceremony", async () => {
      // A second ceremony while the first is pending is rejected outright by
      // Chrome ("A request is already pending").
      vi.mocked(auth.loginWithPasskey).mockReturnValue(pending<void>());
      renderLogin();
      openAdvanced();
      fireEvent.input(nickField(), { target: { value: "alice" } });

      const button = passkeyBtn();
      fireEvent.click(button);
      fireEvent.click(button);

      expect(auth.loginWithPasskey).toHaveBeenCalledTimes(1);
      expect(screen.getByTestId("login-connecting")).toBeInTheDocument();
    });

    it("gives the recovery flow the same in-flight feedback the password login has", async () => {
      vi.mocked(auth.loginWithRecoveryCode).mockReturnValue(pending<void>());
      renderLogin();
      openAdvanced();
      fireEvent.input(nickField(), { target: { value: "alice" } });
      fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
      fireEvent.input(screen.getByLabelText(/^recovery code$/i), {
        target: { value: "abcd-1234" },
      });
      fireEvent.click(screen.getByRole("button", { name: /recover account/i }));

      await waitFor(() => expect(screen.getByTestId("login-connecting")).toBeInTheDocument());
      expect(screen.queryByLabelText(/nick or email/i)).toBeNull();
    });

    it("hands the card back when the alternative door fails", async () => {
      // The latch must not strand the user in the spinner: a refused code
      // reverts to the form with the reason, exactly like Connect does.
      vi.mocked(auth.loginWithRecoveryCode).mockRejectedValue(
        new ApiError(401, "invalid_two_factor"),
      );
      renderLogin();
      openAdvanced();
      fireEvent.input(nickField(), { target: { value: "alice" } });
      fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
      fireEvent.input(screen.getByLabelText(/^recovery code$/i), { target: { value: "nope" } });
      fireEvent.click(screen.getByRole("button", { name: /recover account/i }));

      await waitFor(() => {
        expect(screen.getByRole("alert")).toHaveTextContent(/invalid or already-used/i);
      });
      expect(screen.queryByTestId("login-connecting")).toBeNull();
      expect(nickField()).toBeInTheDocument();
    });
  });

  it("keeps the recovery-code field collapsed until Recovery code is clicked", () => {
    renderLogin();
    openAdvanced();
    expect(screen.queryByLabelText(/^recovery code$/i)).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
    expect(screen.getByLabelText(/^recovery code$/i)).toBeInTheDocument();
  });

  it("submits the identifier and the recovery code together", async () => {
    vi.mocked(auth.loginWithRecoveryCode).mockResolvedValue(undefined);
    renderLogin();
    openAdvanced();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
    fireEvent.input(screen.getByLabelText(/^recovery code$/i), {
      target: { value: "abcd-1234" },
    });
    fireEvent.click(screen.getByRole("button", { name: /recover account/i }));
    await waitFor(() => {
      expect(auth.loginWithRecoveryCode).toHaveBeenCalledWith("alice", "abcd-1234");
    });
  });

  it("surfaces a spent or wrong recovery code as an error", async () => {
    vi.mocked(auth.loginWithRecoveryCode).mockRejectedValue(
      new ApiError(401, "invalid_credentials"),
    );
    renderLogin();
    openAdvanced();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
    fireEvent.input(screen.getByLabelText(/^recovery code$/i), { target: { value: "nope" } });
    fireEvent.click(screen.getByRole("button", { name: /recover account/i }));
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/invalid name or password/i);
    });
  });

  // #724 — the recovery block used to render INSIDE the credential form. Its
  // input carries `required` and its button is `type="button"`, so the form's
  // implicit submission target stayed `onSubmit` (the PASSWORD login) while
  // the recovery input still took part in the form's constraint validation.
  // Two user-visible consequences, one per test.
  const recoveryField = () => screen.getByLabelText(/^recovery code$/i) as HTMLInputElement;

  it("Enter in the recovery field runs recovery, NOT the password login", async () => {
    // The user types a code and presses Enter. Implicit submission used to
    // fire the ENCLOSING form's onSubmit — the password login — with whatever
    // was in the credential fields, and the recovery code was never sent at
    // all. With a nick and an empty password that is the guest path: a fresh
    // anonymous session instead of a recovered account.
    //
    // jsdom implements no implicit submission, so the wrong-flow half of that
    // is not observable here; what IS pinned is the fix's contract — Enter in
    // this field runs recovery, and never the password login.
    vi.mocked(auth.loginWithRecoveryCode).mockResolvedValue(undefined);
    renderLogin();
    openAdvanced();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
    fireEvent.input(recoveryField(), { target: { value: "abcd-1234" } });

    fireEvent.keyDown(recoveryField(), { key: "Enter" });

    await waitFor(() => {
      expect(auth.loginWithRecoveryCode).toHaveBeenCalledWith("alice", "abcd-1234");
    });
    expect(auth.login).not.toHaveBeenCalled();
  });

  it("names an empty recovery code instead of posting it", async () => {
    // `required` used to supply this, from inside the wrong form. Dropping it
    // without replacement would silently POST an empty code.
    renderLogin();
    openAdvanced();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
    fireEvent.click(screen.getByRole("button", { name: /recover account/i }));

    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/recovery code/i);
    });
    expect(auth.loginWithRecoveryCode).not.toHaveBeenCalled();
  });

  it("an abandoned recovery field does not block an ordinary login", async () => {
    // Toggle recovery on, think better of it, leave it empty, click Connect.
    // `required` inside the credential form made native validation refuse the
    // submit and point at a field unrelated to the credentials just typed.
    vi.mocked(auth.login).mockResolvedValue({ kind: "authenticated" });
    renderLogin();
    openAdvanced();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.input(screen.getByLabelText(/password/i), { target: { value: "secret" } });
    fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
    expect(recoveryField().value).toBe("");

    fireEvent.click(connectBtn());

    await waitFor(() => {
      expect(auth.login).toHaveBeenCalledWith("alice", "secret", undefined, {
        ident: "",
        realname: "",
        incognito: false,
      });
    });
  });

  it("refuses to recover with an empty identifier", async () => {
    renderLogin();
    openAdvanced();
    fireEvent.click(screen.getByRole("button", { name: "Recovery code" }));
    fireEvent.input(screen.getByLabelText(/^recovery code$/i), { target: { value: "abcd-1234" } });
    fireEvent.click(screen.getByRole("button", { name: /recover account/i }));
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/account name or email first/i);
    });
    expect(auth.loginWithRecoveryCode).not.toHaveBeenCalled();
  });
});

// #728 — the passkey second factor used to degrade to this form with the
// error discarded. Cancel, no authenticator, a 401 on the assertion, a
// network blip: all four vanished the prompt and produced a bare 2FA form.
// From the outside they were indistinguishable, and a user without their
// phone to hand concludes the passkey itself is broken.
describe("Login — #728 the TOTP fallback says why the passkey didn't run", () => {
  const totpAfterPasskeyFailure = (passkeyError: unknown) => {
    vi.mocked(auth.login).mockResolvedValue({
      kind: "totp",
      challengeToken: "challenge-123",
      passkeyError,
    });
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice@example.com" } });
    fireEvent.input(screen.getByLabelText(/password/i), { target: { value: "secret" } });
    fireEvent.click(connectBtn());
  };

  it("names a dismissed prompt above the code field", async () => {
    totpAfterPasskeyFailure(new Error("Passkey authentication cancelled"));

    const note = await screen.findByTestId("totp-passkey-fallback");
    expect(note).toHaveTextContent(/Passkey authentication cancelled/);
    expect(note).toHaveTextContent(/authenticator or a recovery code/i);
    expect(note.textContent).toBe(
      "Passkey sign-in didn't complete. Passkey authentication cancelled Use your authenticator or a recovery code instead.",
    );
  });

  it("renders a server refusal as friendly copy, not a wire token", async () => {
    totpAfterPasskeyFailure(new ApiError(401, "invalid_credentials"));

    const note = await screen.findByTestId("totp-passkey-fallback");
    expect(note).toHaveTextContent("Invalid name or password.");
    expect(screen.queryByText(/401 invalid_credentials/)).toBeNull();
  });

  it("says nothing when no passkey was attempted", async () => {
    totpAfterPasskeyFailure(null);

    await screen.findByTestId("totp-login-form");
    expect(screen.queryByTestId("totp-passkey-fallback")).toBeNull();
  });

  it("drops the note when the user backs out to the credential form", async () => {
    totpAfterPasskeyFailure(new Error("Passkey authentication cancelled"));
    await screen.findByTestId("totp-passkey-fallback");

    fireEvent.click(screen.getByRole("button", { name: /back/i }));

    expect(screen.queryByTestId("totp-passkey-fallback")).toBeNull();
    expect(nickField()).toBeInTheDocument();
  });
});

describe("Login — mobile-keyboard guard (#138, carried forward)", () => {
  it("keeps autocapitalize/autocorrect/spellcheck/autocomplete on the nick field", () => {
    renderLogin();
    const field = nickField();
    expect(field).toHaveAttribute("autocapitalize", "none");
    expect(field).toHaveAttribute("autocorrect", "off");
    expect(field).toHaveAttribute("spellcheck", "false");
    expect(field).toHaveAttribute("autocomplete", "username");
  });
});

describe("Login — friendly error copy (carried forward)", () => {
  it("displays a friendly error when ApiError code is invalid_credentials (S47)", async () => {
    vi.mocked(auth.login).mockRejectedValue(new ApiError(401, "invalid_credentials"));
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.input(screen.getByLabelText(/password/i), { target: { value: "wrong" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/invalid name or password/i);
    });
  });

  it("renders too_many_sessions copy on 503", async () => {
    vi.mocked(auth.login).mockRejectedValue(new ApiError(503, "too_many_sessions"));
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(
        /already at the session limit for this network from this device/i,
      );
    });
  });

  it("renders connect_timeout copy on 503", async () => {
    vi.mocked(auth.login).mockRejectedValue(new ApiError(503, "connect_timeout"));
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/handshake didn't complete/i);
    });
  });

  it("falls through to the raw ApiError message for unrelated codes (S47)", async () => {
    vi.mocked(auth.login).mockRejectedValue(new ApiError(500, "some_invalid_credentials_thing"));
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/some_invalid_credentials_thing/);
    });
    expect(screen.queryByText(/invalid name or password/i)).toBeNull();
  });
});

describe("Login — captcha flow (carried forward)", () => {
  it("renders captcha widget when login responds 400 captcha_required", async () => {
    vi.mocked(auth.login).mockRejectedValueOnce(
      new ApiError(400, "captcha_required", { site_key: "k", provider: "turnstile" }),
    );
    vi.mocked(mountCaptchaWidget).mockResolvedValue(() => undefined);
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(mountCaptchaWidget).toHaveBeenCalled();
    });
    const call = vi.mocked(mountCaptchaWidget).mock.calls[0];
    if (call === undefined) throw new Error("mountCaptchaWidget not called");
    expect(call[0]).toBe("turnstile");
    expect(call[1]).toBeInstanceOf(HTMLElement);
    expect(call[2]).toBe("k");
    expect(typeof call[3]).toBe("function");
  });

  it("submits captcha_token after solve callback", async () => {
    vi.mocked(auth.login)
      .mockRejectedValueOnce(
        new ApiError(400, "captcha_required", { site_key: "k", provider: "turnstile" }),
      )
      .mockResolvedValueOnce({ kind: "authenticated" });
    vi.mocked(mountCaptchaWidget).mockResolvedValue(() => undefined);
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(mountCaptchaWidget).toHaveBeenCalled();
    });
    const call = vi.mocked(mountCaptchaWidget).mock.calls[0];
    if (call === undefined) throw new Error("mountCaptchaWidget not called");
    const onSolve = call[3];
    onSolve("solved-token");
    await waitFor(() => {
      expect(auth.login).toHaveBeenCalledWith("alice", null, "solved-token", {
        ident: "",
        realname: "",
        incognito: false,
      });
    });
  });

  it("shows generic message when provider is 'disabled' (H4)", async () => {
    vi.mocked(auth.login).mockRejectedValueOnce(
      new ApiError(400, "captcha_required", { site_key: "", provider: "disabled" }),
    );
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(/verification temporarily unavailable/i);
    });
    expect(screen.queryByText(/captcha_required/)).toBeNull();
    expect(mountCaptchaWidget).not.toHaveBeenCalled();
  });
});

// #740 — the CSS half of this pair is pinned in sharedButtonRules.test.ts.
// This is the other half: a shared rule that nothing wears is the #734
// failure mode inverted, and the two buttons this rule unifies sit in one
// flex row under align-items: center, so a class missing from one of them
// is a visible height mismatch rather than a cosmetic nit.
describe("Login — #740 the quiet text-buttons wear the shared class", () => {
  it("puts .login-quiet-button on the Advanced toggle and on both alt-auth buttons", () => {
    renderLogin();
    openAdvanced();
    const quiet = [screen.getByRole("button", { name: /Advanced/ }), passkeyBtn(), recoveryBtn()];
    for (const button of quiet) {
      expect(button.classList.contains("login-quiet-button")).toBe(true);
    }
  });

  it("keeps the per-instance classes the e2e clicks as strict single matches", () => {
    // issue281: `.login-advanced-toggle` must stay ONE element per rendered
    // branch. #1322 moved the alt-auth pair behind the disclosure, so their
    // count is now a FUNCTION of the toggle: zero collapsed, two open. The
    // toggle's own count is invariant across both — that is the contract
    // issue281 clicks, and hiding the pair must not perturb it.
    renderLogin();
    expect(document.querySelectorAll(".login-advanced-toggle")).toHaveLength(1);
    expect(document.querySelectorAll(".login-alt-auth")).toHaveLength(0);

    openAdvanced();

    expect(document.querySelectorAll(".login-advanced-toggle")).toHaveLength(1);
    expect(document.querySelectorAll(".login-alt-auth")).toHaveLength(2);
  });
});

describe("Login — issue 2778, the button that opens the install page", () => {
  const installBtn = () => screen.queryByRole("button", { name: "Install app" });

  afterEach(() => {
    closeInstallPage();
    localStorage.clear();
    resetPlatformStubs();
  });

  it("is there in a browser tab with no choice stored", () => {
    renderLogin();
    expect(installBtn()).toBeInTheDocument();
  });

  it("is there in a browser tab where 'Continue from browser' was chosen", () => {
    localStorage.setItem("cic.installChoice", "browser");
    renderLogin();
    expect(installBtn()).toBeInTheDocument();
  });

  it.each([
    ["display-mode: standalone", () => stubMatchMedia(true)],
    ["navigator.standalone", () => stubNavigatorStandalone(true)],
  ])("is not there in the installed app (%s)", (_probe, install) => {
    install();
    renderLogin();
    expect(connectBtn()).toBeInTheDocument();
    expect(installBtn()).toBeNull();
  });

  it("opens the page without a login, and has the focus back when it closes", () => {
    renderLogin();
    fireEvent.click(installBtn() as HTMLElement);
    expect(installPageOpen()).toBe(true);
    expect(auth.login).not.toHaveBeenCalled();
    nickField().focus();
    closeInstallPage();
    expect(installPageOpen()).toBe(false);
    expect(installBtn()).toHaveFocus();
  });

  it("is not in the second factor's form, and is back with the first one", async () => {
    vi.mocked(auth.login).mockResolvedValue({
      kind: "totp",
      challengeToken: "challenge",
      passkeyError: null,
    });
    renderLogin();
    fireEvent.input(nickField(), { target: { value: "alice" } });
    fireEvent.click(connectBtn());
    await screen.findByTestId("totp-login-form");
    expect(installBtn()).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: /back/i }));
    expect(installBtn()).toBeInTheDocument();
  });
});
