import { render, screen, waitFor } from "@solidjs/testing-library";
import { beforeEach, describe, expect, it, vi } from "vitest";

// #1404 — the token arrives in the fragment, so there is no `useParams` to
// mock any more: the component reads `window.location.hash` and jsdom gives
// us a real one. Mocking a param accessor here would have re-created the
// path-shaped world in the test while production had left it.
const routerHolder = vi.hoisted(() => ({
  navigate: vi.fn(),
}));
vi.mock("@solidjs/router", () => ({
  useNavigate: () => routerHolder.navigate,
}));

// Put a token in the address bar the way a followed link would.
const landOn = (hash: string) => {
  window.history.replaceState(null, "", `/share${hash}`);
};

const apiHolder = vi.hoisted(() => ({
  consumeShareToken: vi.fn(),
}));
vi.mock("../lib/api", async (importOriginal) => ({
  ApiError: (await importOriginal<typeof import("../lib/api")>()).ApiError,
  consumeShareToken: apiHolder.consumeShareToken,
  // 2026-06-01 (unread-badges-from-cursor cluster, bucket B2):
  // selection.ts now imports isContentKind from api.ts for the badge
  // memo derivation. Any test importing selection (directly or
  // transitively) needs the classifier in its api mock.
  isContentKind: (k: string) => k === "privmsg" || k === "notice" || k === "action",
}));

const authHolder = vi.hoisted(() => ({
  installSession: vi.fn(),
}));
vi.mock("../lib/auth", () => ({
  installSession: authHolder.installSession,
}));

import { ApiError } from "../lib/api";
import { t } from "../lib/i18n";
import ShareConsume from "../ShareConsume";

beforeEach(() => {
  vi.clearAllMocks();
  landOn("#signed-payload");
});

describe("ShareConsume", () => {
  it("posts to consume on mount and installs the session on success", async () => {
    apiHolder.consumeShareToken.mockResolvedValue({
      token: "new-bearer-uuid",
      // #211 phase 7 — the visitor subject wire carries only
      // {kind, id, registered}; nick/network_slug moved to GET /networks.
      subject: { kind: "visitor", id: "v1", registered: false },
    });

    render(() => <ShareConsume />);

    await waitFor(() => {
      expect(apiHolder.consumeShareToken).toHaveBeenCalledWith("signed-payload");
    });

    await waitFor(() => {
      expect(authHolder.installSession).toHaveBeenCalledWith({
        token: "new-bearer-uuid",
        subject: { kind: "visitor", id: "v1", registered: false },
      });
      expect(routerHolder.navigate).toHaveBeenCalledWith("/", { replace: true });
    });
  });

  it("says in words that the link is too old", async () => {
    apiHolder.consumeShareToken.mockRejectedValue(new ApiError(410, "share_token_expired"));

    render(() => <ShareConsume />);

    await waitFor(() => {
      expect(screen.getByTestId("share-consume-error").textContent).toBe(
        t("apiError.shareTokenExpired"),
      );
    });

    // No session install, no nav home
    expect(authHolder.installSession).not.toHaveBeenCalled();
    expect(routerHolder.navigate).not.toHaveBeenCalledWith("/", { replace: true });
  });

  it("says in words that the link was already used", async () => {
    apiHolder.consumeShareToken.mockRejectedValue(new ApiError(410, "share_token_consumed"));

    render(() => <ShareConsume />);

    await waitFor(() => {
      expect(screen.getByTestId("share-consume-error").textContent).toBe(
        t("apiError.shareTokenConsumed"),
      );
    });
  });

  it.each([
    [401, "unauthorized"],
    [404, "not_found"],
  ])("a damaged link or a deleted account (%i %s) is about the link", async (status, code) => {
    apiHolder.consumeShareToken.mockRejectedValue(new ApiError(status, code));

    render(() => <ShareConsume />);

    await waitFor(() => {
      expect(screen.getByTestId("share-consume-error").textContent).toBe(
        t("shareConsume.missingToken"),
      );
    });
  });

  it("clicking 'go to login' navigates to /login", async () => {
    apiHolder.consumeShareToken.mockRejectedValue(new ApiError(404, "not_found"));

    render(() => <ShareConsume />);

    await waitFor(() => expect(screen.getByTestId("share-consume-go-login")).toBeInTheDocument());

    screen.getByTestId("share-consume-go-login").click();

    expect(routerHolder.navigate).toHaveBeenCalledWith("/login", { replace: true });
  });

  // #1404 — the fragment keeps the token off the wire; these three keep it
  // out of the address bar and out of history, which is the other half.
  describe("the token does not linger in the URL", () => {
    it("is already gone from the bar by the time the request goes out", async () => {
      // Pre-state: the bar really does carry the token before we render.
      // Without this the assertions below would also pass on a component
      // that never saw a fragment at all.
      expect(window.location.hash).toBe("#signed-payload");

      // Sampled INSIDE the call rather than after it: "empty afterwards" is
      // what scrubbing on success also produced, and that left every failed
      // or unredeemed link sitting in the bar. The property is ordering.
      let hashDuringRequest: string | null = null;
      apiHolder.consumeShareToken.mockImplementation(async (token: string) => {
        hashDuringRequest = window.location.hash;
        return {
          token: `bearer-for-${token}`,
          subject: { kind: "visitor", id: "v1", registered: false },
        };
      });

      render(() => <ShareConsume />);

      await waitFor(() => {
        expect(apiHolder.consumeShareToken).toHaveBeenCalledWith("signed-payload");
      });

      expect(hashDuringRequest).toBe("");
      expect(window.location.pathname).toBe("/share");
    });

    it("is gone after a REFUSED consume too, not only a successful one", async () => {
      apiHolder.consumeShareToken.mockRejectedValue(new ApiError(410, "share_token_consumed"));

      render(() => <ShareConsume />);

      await waitFor(() => {
        expect(screen.getByTestId("share-consume-error").textContent).toBe(
          t("apiError.shareTokenConsumed"),
        );
      });

      // The scrub is unconditional: a consume that fails clears the
      // fragment exactly like one that succeeds.
      expect(window.location.hash).toBe("");
    });

    it("says locally that the link has no session when there is no fragment, spending no request", async () => {
      landOn("");

      render(() => <ShareConsume />);

      await waitFor(() => {
        expect(screen.getByTestId("share-consume-error").textContent).toBe(
          "This link contains no session.",
        );
      });

      expect(apiHolder.consumeShareToken).not.toHaveBeenCalled();
    });
  });
});
