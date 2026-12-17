import { fireEvent, render, screen, waitFor } from "@solidjs/testing-library";
import { beforeEach, describe, expect, it, vi } from "vitest";

// #386 — ban-management modal. Interactive `/banlist` surface: list rows,
// add a ban via the mask builder (on-demand userhost lookup, fail-closed),
// remove a ban, op-gate as a HINT (never a hard block — vjt decision #2).
// #1251 — the same surface for EVERY type-A list the network offers: a mode
// switcher driven by the server-published queryable set, and editing that
// stays `b`-only (the other lists are a viewer).

const socketMock = vi.hoisted(() => ({
  resolveUserhost: vi.fn(),
  pushChannelBan: vi.fn().mockResolvedValue(undefined),
  pushChannelUnban: vi.fn().mockResolvedValue(undefined),
  pushChannelBanlist: vi.fn().mockResolvedValue(undefined),
}));
vi.mock("../lib/socket", () => socketMock);

// Overlay lock is a no-op in jsdom (no real scroller); stub it.
vi.mock("../lib/overlayScrollLock", () => ({ createOverlayLock: vi.fn() }));

// canEdit is controlled per-test — the op-gate HINT (decision #2), never a gate.
const editPermMock = vi.hoisted(() => ({ canEdit: true }));
vi.mock("../lib/channelEditPerm", () => ({
  ownHoldsChannelEditorSigil: () => editPermMock.canEdit,
}));

// #1251 — the modal reads the network's queryable list-mode set from the
// isupport store. Default here is a solanum-ish multi-list network so the
// switcher renders; the single-list case gets its own test.
const isupportMock = vi.hoisted(() => ({ listModesQueryable: ["b", "e", "I"] }));
vi.mock("../lib/isupport", () => ({
  // #1861 — the nick fold is per-network now; the store-reading half
  // lives here. `"ascii"` is the production posture (bahamut/Azzurra).
  casemappingForNetwork: () => "ascii" as const,
  isupportForNetwork: () => ({ listModesQueryable: isupportMock.listModesQueryable }),
}));

vi.mock("../lib/networks", () => ({
  // #1861 — casemappingForSlug (lib/casemapping.ts) resolves the fold
  // through this map, so the mock has to carry it.
  networkIdBySlug: () => undefined,
  networks: vi.fn(() => [
    { id: 1, slug: "bahamut", nick: "vjt", inserted_at: "x", updated_at: "y" },
  ]),
}));

import BanlistModal from "../BanlistModal";
import { ChannelPushError } from "../lib/api";
import { setBanlistBundle } from "../lib/banlistCard";
import { banlistModalState, closeBanlistModal, openBanlistModal } from "../lib/banlistModal";
import type { CommandContext } from "../lib/commands/context";
import { banlistCommand } from "../lib/commands/mode";
import { friendlyError } from "../lib/friendlyError";
import { NoReply, REPLY_DEADLINE_MS } from "../lib/transportFailure";

const BUNDLE = {
  network: "bahamut",
  channel: "#bofh",
  mode: "b",
  entries: [
    { mask: "*!*@banned.host", setter: "op!u@h", set_ts: "1784572878" },
    { mask: "evil!*@spam.net", setter: null, set_ts: null },
  ],
};

describe("BanlistModal", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    editPermMock.canEdit = true;
    isupportMock.listModesQueryable = ["b", "e", "I"];
    closeBanlistModal();
  });

  it("renders nothing when closed", () => {
    const { container } = render(() => <BanlistModal />);
    expect(container.querySelector("[data-testid='banlist-modal']")).toBeNull();
  });

  it("lists the channel's bans (mask + setter) when open for that channel", () => {
    setBanlistBundle("bahamut", BUNDLE);
    openBanlistModal("bahamut", "#bofh", "b");
    render(() => <BanlistModal />);
    const modal = screen.getByTestId("banlist-modal");
    expect(modal.textContent).toContain("#bofh");
    expect(modal.textContent).toContain("*!*@banned.host");
    expect(modal.textContent).toContain("evil!*@spam.net");
    expect(modal.textContent).toContain("op!u@h");
  });

  it("add-by-nick with host form → resolves userhost, bans *!*@host, re-queries", async () => {
    socketMock.resolveUserhost.mockResolvedValue({ user: "ident", host: "evil.host.net" });
    setBanlistBundle("bahamut", BUNDLE);
    openBanlistModal("bahamut", "#bofh", "b");
    render(() => <BanlistModal />);

    fireEvent.input(screen.getByTestId("banlist-add-input"), { target: { value: "alice" } });
    // default form is "host"
    fireEvent.click(screen.getByTestId("banlist-add-btn"));

    await waitFor(() => expect(socketMock.pushChannelBan).toHaveBeenCalled());
    expect(socketMock.resolveUserhost).toHaveBeenCalledWith(1, "alice");
    expect(socketMock.pushChannelBan).toHaveBeenCalledWith(1, "#bofh", "*!*@evil.host.net");
    // the query made on open, and a re-query after a successful add
    expect(socketMock.pushChannelBanlist.mock.calls).toEqual([
      [1, "#bofh", "b"],
      [1, "#bofh", "b"],
    ]);
  });

  it("add-by-nick host form with unknown host → fail-closed error, NO ban", async () => {
    socketMock.resolveUserhost.mockResolvedValue(null); // cache miss
    openBanlistModal("bahamut", "#bofh", "b");
    render(() => <BanlistModal />);

    fireEvent.input(screen.getByTestId("banlist-add-input"), { target: { value: "ghost" } });
    fireEvent.click(screen.getByTestId("banlist-add-btn"));

    const err = await screen.findByTestId("banlist-modal-error");
    expect(err.textContent).toMatch(/host unknown/i);
    expect(err.textContent).toMatch(/whois/i);
    expect(socketMock.pushChannelBan).not.toHaveBeenCalled();
  });

  it("explicit mask input passes verbatim (no userhost lookup)", async () => {
    openBanlistModal("bahamut", "#bofh", "b");
    render(() => <BanlistModal />);

    fireEvent.input(screen.getByTestId("banlist-add-input"), {
      target: { value: "*!*@typed.mask" },
    });
    fireEvent.click(screen.getByTestId("banlist-add-btn"));

    await waitFor(() => expect(socketMock.pushChannelBan).toHaveBeenCalled());
    expect(socketMock.resolveUserhost).not.toHaveBeenCalled();
    expect(socketMock.pushChannelBan).toHaveBeenCalledWith(1, "#bofh", "*!*@typed.mask");
  });

  it("remove button unbans the mask and re-queries", async () => {
    setBanlistBundle("bahamut", BUNDLE);
    openBanlistModal("bahamut", "#bofh", "b");
    render(() => <BanlistModal />);

    const [firstRemove] = screen.getAllByTestId("banlist-remove-btn");
    if (!firstRemove) throw new Error("expected a remove button");
    fireEvent.click(firstRemove);

    await waitFor(() => expect(socketMock.pushChannelUnban).toHaveBeenCalled());
    expect(socketMock.pushChannelUnban).toHaveBeenCalledWith(1, "#bofh", "*!*@banned.host");
    expect(socketMock.pushChannelBanlist.mock.calls).toEqual([
      [1, "#bofh", "b"],
      [1, "#bofh", "b"],
    ]);
  });

  it("op-gate is a HINT: non-op sees the note but the Add button stays clickable", async () => {
    editPermMock.canEdit = false;
    socketMock.resolveUserhost.mockResolvedValue({ user: "ident", host: "evil.host.net" });
    openBanlistModal("bahamut", "#bofh", "b");
    render(() => <BanlistModal />);

    // the hint is shown
    expect(screen.getByTestId("banlist-modal").textContent).toMatch(/not opped/i);
    // …but the mutating action is NOT disabled and still fires (server decides via 482)
    const addBtn = screen.getByTestId("banlist-add-btn") as HTMLButtonElement;
    expect(addBtn.disabled).toBe(false);
    fireEvent.input(screen.getByTestId("banlist-add-input"), { target: { value: "alice" } });
    fireEvent.click(addBtn);
    await waitFor(() => expect(socketMock.pushChannelBan).toHaveBeenCalled());
  });

  // #1251 — the switcher renders the SERVER's queryable set, re-queries on
  // switch, and the stale-bundle guard now covers the mode as well as the
  // channel: a `b` bundle must not render under an "Exempts" heading.
  it("mode switcher lists the network's queryable lists and re-queries on switch", () => {
    setBanlistBundle("bahamut", BUNDLE);
    openBanlistModal("bahamut", "#bofh", "b");
    render(() => <BanlistModal />);

    expect(screen.getByTestId("banlist-mode-switcher").textContent).toContain("Exempts");
    expect(screen.getByTestId("banlist-modal").textContent).toContain("Bans: #bofh");

    fireEvent.click(screen.getByTestId("banlist-mode-e"));

    expect(socketMock.pushChannelBanlist.mock.calls).toEqual([
      [1, "#bofh", "b"],
      [1, "#bofh", "e"],
    ]);
    const modal = screen.getByTestId("banlist-modal");
    expect(modal.textContent).toContain("Exempts: #bofh");
    // the +b rows are NOT re-labelled as exempts while the +e reply is in flight
    expect(modal.textContent).not.toContain("*!*@banned.host");
  });

  // issue 2738 — the server refuses a list query in the push reply and nowhere
  // else: no numeric, no bundle. Dropped, the modal said "Loading…" forever.
  describe("a list query the server does not serve", () => {
    const err = new NoReply(REPLY_DEADLINE_MS);
    const refusal = `couldn't load the list: ${friendlyError(err)}`;
    const errors = () => screen.queryAllByTestId("banlist-modal-error").map((e) => e.textContent);
    const modalText = () => screen.getByTestId("banlist-modal").textContent;
    const settle = () => new Promise((r) => setTimeout(r, 0));

    // The next query stays open until the test answers it.
    function heldQuery(): { answer: () => void; refuse: (e: unknown) => void } {
      let answer: () => void = () => {};
      let refuse: (e: unknown) => void = () => {};
      socketMock.pushChannelBanlist.mockReturnValueOnce(
        new Promise<void>((resolve, reject) => {
          answer = resolve;
          refuse = reject;
        }),
      );
      return { answer, refuse };
    }

    // The bundle store outlives a test, so each starts with nothing loaded.
    beforeEach(() => setBanlistBundle("bahamut", { ...BUNDLE, channel: "#elsewhere" }));

    it("on open: says why, and stops saying Loading", async () => {
      socketMock.pushChannelBanlist.mockRejectedValueOnce(err);
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);

      await waitFor(() => expect(errors()).toEqual([refusal]));
      expect(modalText()).not.toContain("Loading");
    });

    it("on a switch: says why, and stops saying Loading", async () => {
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      socketMock.pushChannelBanlist.mockRejectedValueOnce(err);
      fireEvent.click(screen.getByTestId("banlist-mode-e"));

      await waitFor(() => expect(errors()).toEqual([refusal]));
      expect(modalText()).not.toContain("Loading");
    });

    it("on the re-query after an unban: says why, and keeps the rows it had", async () => {
      setBanlistBundle("bahamut", BUNDLE);
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      socketMock.pushChannelBanlist.mockRejectedValueOnce(err);
      const [firstRemove] = screen.getAllByTestId("banlist-remove-btn");
      if (!firstRemove) throw new Error("expected a remove button");
      fireEvent.click(firstRemove);

      await waitFor(() => expect(errors()).toEqual([refusal]));
      expect(modalText()).toContain("*!*@banned.host");
    });

    it("answered after the modal moved on: the refusal does not land on the other list", async () => {
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      const exempts = heldQuery();
      fireEvent.click(screen.getByTestId("banlist-mode-e"));
      fireEvent.click(screen.getByTestId("banlist-mode-I"));
      exempts.refuse(err);
      await settle();

      expect(errors()).toEqual([]);
      expect(modalText()).toContain("Loading");
    });

    it("an error does not follow the modal to another channel", async () => {
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      socketMock.pushChannelBanlist.mockRejectedValueOnce(err);
      fireEvent.click(screen.getByTestId("banlist-mode-e"));
      await waitFor(() => expect(errors()).toEqual([refusal]));

      closeBanlistModal();
      openBanlistModal("bahamut", "#other", "b");
      expect(errors()).toEqual([]);

      fireEvent.click(screen.getByTestId("banlist-add-btn"));
      expect(errors()).toEqual(["enter a nick or a mask"]);
      openBanlistModal("bahamut", "#bofh", "b");
      expect(errors()).toEqual([]);
    });

    // Review F5, first probe. "Try again in a moment" is what the copy says, so
    // Refresh is the next thing pressed.
    it("Refresh after a refusal: the error goes at the click, Loading is back, the rows stand alone", async () => {
      socketMock.pushChannelBanlist.mockRejectedValueOnce(err);
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      await waitFor(() => expect(errors()).toEqual([refusal]));

      fireEvent.click(screen.getByTestId("banlist-refresh"));
      expect(errors()).toEqual([]);
      expect(modalText()).toContain("Loading");

      setBanlistBundle("bahamut", BUNDLE);
      await settle();
      expect(errors()).toEqual([]);
      expect(modalText()).toContain("*!*@banned.host");
    });

    // Review F5, second probe.
    it("only the latest query's refusal counts: an older one lands on nothing", async () => {
      const first = heldQuery();
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      const second = heldQuery();
      fireEvent.click(screen.getByTestId("banlist-refresh"));

      first.refuse(new ChannelPushError("no_session"));
      await settle();
      expect(errors()).toEqual([]);
      expect(modalText()).toContain("Loading");

      second.refuse(err);
      await waitFor(() => expect(errors()).toEqual([refusal]));
    });

    // Review F6: the reply to `/banlist` is lost, Refresh loads the rows, the
    // operator starts typing a mask, and then the first query's deadline fires.
    it("a deadline that fires late does not take the modal, the rows or the typing away", async () => {
      render(() => <BanlistModal />);
      const lost = heldQuery();
      const command = banlistCommand({ kind: "banlist", channel: "#bofh", mode: "b" }, {
        networkSlug: "bahamut",
        requireNetworkId: () => 1,
      } as unknown as CommandContext);
      expect(banlistModalState()).toEqual({ networkSlug: "bahamut", channel: "#bofh", mode: "b" });
      expect(socketMock.pushChannelBanlist.mock.calls).toEqual([[1, "#bofh", "b"]]);

      fireEvent.click(screen.getByTestId("banlist-refresh"));
      setBanlistBundle("bahamut", BUNDLE);
      const input = screen.getByTestId("banlist-add-input") as HTMLInputElement;
      fireEvent.input(input, { target: { value: "*!*@half.ty" } });

      lost.refuse(err);
      await settle();
      expect(screen.queryByTestId("banlist-modal")).not.toBeNull();
      expect(modalText()).toContain("*!*@banned.host");
      expect(input.value).toBe("*!*@half.ty");
      expect(errors()).toEqual([]);
      expect(await command).toEqual({ ok: true });
    });

    // A NoReply is "unknown", and the rows are the answer it was missing. They
    // can come without the reply: the link dropped under it, or another session
    // of the same account asked for the same list.
    it.each(["before", "after"])("rows that arrive %s the deadline answer it", async (order) => {
      const query = heldQuery();
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      if (order === "before") setBanlistBundle("bahamut", BUNDLE);
      query.refuse(err);
      await settle();
      if (order === "after") {
        expect(errors()).toEqual([refusal]);
        setBanlistBundle("bahamut", BUNDLE);
      }

      expect(errors()).toEqual([]);
      expect(modalText()).toContain("*!*@banned.host");
    });

    it("the rows of another list are not the answer", async () => {
      setBanlistBundle("bahamut", BUNDLE);
      const query = heldQuery();
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      setBanlistBundle("bahamut", { ...BUNDLE, channel: "#elsewhere" });
      query.refuse(err);

      await waitFor(() => expect(errors()).toEqual([refusal]));
    });

    it("a refusal the server did send is said, whatever rows an earlier query brought", async () => {
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      const query = heldQuery();
      fireEvent.click(screen.getByTestId("banlist-refresh"));
      setBanlistBundle("bahamut", BUNDLE);
      const refused = new ChannelPushError("rate_limited");
      query.refuse(refused);

      await waitFor(() =>
        expect(errors()).toEqual([`couldn't load the list: ${friendlyError(refused)}`]),
      );
    });

    it("a re-query does not wipe the refusal of another edit", async () => {
      setBanlistBundle("bahamut", BUNDLE);
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      const refused = new ChannelPushError("rate_limited");
      socketMock.pushChannelUnban.mockRejectedValueOnce(refused);
      const [first, second] = screen.getAllByTestId("banlist-remove-btn");
      if (!first || !second) throw new Error("expected two remove buttons");
      fireEvent.click(first);
      fireEvent.click(second);

      await waitFor(() => expect(socketMock.pushChannelBanlist).toHaveBeenCalledTimes(2));
      await settle();
      expect(errors()).toEqual([`unban failed: ${friendlyError(refused)}`]);
    });

    it("a failed edit does not hide that the list is still loading", async () => {
      openBanlistModal("bahamut", "#bofh", "b");
      render(() => <BanlistModal />);
      fireEvent.click(screen.getByTestId("banlist-add-btn"));

      expect(errors()).toEqual(["enter a nick or a mask"]);
      expect(modalText()).toContain("Loading");
    });
  });

  it("a single-list network (bahamut: b only) renders no switcher", () => {
    isupportMock.listModesQueryable = ["b"];
    setBanlistBundle("bahamut", BUNDLE);
    openBanlistModal("bahamut", "#bofh", "b");
    render(() => <BanlistModal />);

    expect(screen.queryByTestId("banlist-mode-switcher")).toBeNull();
    expect(screen.getByTestId("banlist-modal").textContent).toContain("*!*@banned.host");
  });

  it("a non-b list is read-only: rows render, add/remove do not", () => {
    setBanlistBundle("bahamut", { ...BUNDLE, mode: "e" });
    openBanlistModal("bahamut", "#bofh", "e");
    render(() => <BanlistModal />);

    const modal = screen.getByTestId("banlist-modal");
    expect(modal.textContent).toContain("*!*@banned.host");
    expect(screen.queryByTestId("banlist-add-btn")).toBeNull();
    expect(screen.queryAllByTestId("banlist-remove-btn")).toHaveLength(0);
    expect(screen.getByTestId("banlist-modal-readonly").textContent).toContain("/mode #bofh +e");
  });

  it("guards a stale prior-channel bundle (shows Loading until the right one arrives)", () => {
    // bundle is for #bofh; modal opened for #other → don't render #bofh's bans.
    setBanlistBundle("bahamut", BUNDLE);
    openBanlistModal("bahamut", "#other", "b");
    render(() => <BanlistModal />);
    const modal = screen.getByTestId("banlist-modal");
    expect(modal.textContent).not.toContain("*!*@banned.host");
    expect(modal.textContent).toContain("Loading");
  });

  // issue 1831 — a modal opened SYNCHRONOUSLY from a compose-line submit
  // mounts its backdrop under the finger before the browser has dispatched
  // the tap's synthesised `click`. `banlistCommand` reaches
  // `openBanlistModal` with no `await` ahead of it, so the backdrop exists by
  // the time the compat mouse events are hit-tested; they hit-test against
  // the NEW layout, land on the backdrop, and the dismiss fires in the same
  // gesture that opened it. Symptom: "the modal is opened and does not
  // appear". The send button's own click swallow (#925/#1059) cannot help —
  // it only guards clicks that still reach the BUTTON, and this one does not.
  //
  // The cure is the doctrine #925 already applied to that button: activation
  // rides the POINTER, not the click. A dismiss that never saw the press
  // which began the interaction is not a dismiss. Structural, not a timing
  // guard — #1059 already ruled that deferring by a frame "makes the guard
  // timing-dependent, which is the shape of the bug, not of its remedy".
  describe("backdrop dismiss is armed by the press, not by the click (issue 1831)", () => {
    const backdropIn = (container: HTMLElement): HTMLElement => {
      const el = container.querySelector<HTMLElement>(".banlist-modal-backdrop");
      if (el === null) throw new Error("no banlist backdrop rendered");
      return el;
    };

    it("ignores a click the backdrop never received a pointerdown for", () => {
      setBanlistBundle("bahamut", BUNDLE);
      openBanlistModal("bahamut", "#bofh", "b");
      const { container } = render(() => <BanlistModal />);

      fireEvent.click(backdropIn(container));

      expect(banlistModalState()).not.toBeNull();
      expect(screen.queryByTestId("banlist-modal")).not.toBeNull();
    });

    it("still dismisses on a press and release that both land on the backdrop", () => {
      setBanlistBundle("bahamut", BUNDLE);
      openBanlistModal("bahamut", "#bofh", "b");
      const { container } = render(() => <BanlistModal />);

      const backdrop = backdropIn(container);
      fireEvent.pointerDown(backdrop);
      fireEvent.click(backdrop);

      expect(banlistModalState()).toBeNull();
    });

    it("a press that starts INSIDE the dialog does not dismiss on release", () => {
      setBanlistBundle("bahamut", BUNDLE);
      openBanlistModal("bahamut", "#bofh", "b");
      const { container } = render(() => <BanlistModal />);

      fireEvent.pointerDown(screen.getByTestId("banlist-modal"));
      fireEvent.click(backdropIn(container));

      expect(banlistModalState()).not.toBeNull();
    });
  });
});
