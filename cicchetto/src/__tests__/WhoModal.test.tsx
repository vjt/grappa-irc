import { fireEvent, render, screen, waitFor } from "@solidjs/testing-library";
import { afterEach, describe, expect, it } from "vitest";
import type { WhoReply, WhoUser } from "../lib/api";
import { channelKey } from "../lib/channelKey";
import { SELECTABLE_TEXT_CLASS } from "../lib/keepKeyboard";
import { seedFromTest } from "../lib/members";
import {
  __resetForTest,
  overlayEscapeDepth,
  runTopmostOverlayEscape,
} from "../lib/overlayScrollLock";
import { setSelectedChannel } from "../lib/selection";
import { dismissWhoModal, setWhoReply } from "../lib/whoModal";
import WhoModal from "../WhoModal";

// #169 — WhoModal renders the buffered /who roster as a flat per-user table
// (nick, flags, user@host, server, hops, realname), a "target — N user/users"
// heading, an End-of-WHO footer, and dismisses on the close button / Esc. The
// nick-click → open-query interaction is covered end-to-end in e2e (it reuses
// the tested MembersPane verb pair).

const SLUG = "azzurra";

const row = (over: Partial<WhoUser>): WhoUser => ({
  nick: "alice",
  user: "au",
  host: "ah.example.org",
  server: "irc.test.org",
  modes: "H",
  hops: 0,
  realname: "Alice Liddell",
  channel: "#bofh",
  ...over,
});

const roster = (users: WhoUser[]): WhoReply => ({
  network: SLUG,
  target: "#bofh",
  users,
});

const focusNetwork = (): void =>
  setSelectedChannel({ networkSlug: SLUG, channelName: "#bofh", kind: "channel" });

describe("WhoModal (#169)", () => {
  afterEach(() => {
    dismissWhoModal(SLUG);
    setSelectedChannel(null);
    __resetForTest();
  });

  it("renders the target + user-count heading and the End-of-WHO footer", () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "alice" }), row({ nick: "bob", modes: "H@" })]));
    render(() => <WhoModal />);
    const modal = screen.getByTestId("who-modal");
    expect(modal.textContent).toContain("#bofh — 2 people");
    expect(modal.textContent).toContain("End of /WHO list: 2");
  });

  it("renders parsed per-user rows (user@host, decoded flags, realname)", () => {
    focusNetwork();
    setWhoReply(
      SLUG,
      roster([
        row({
          nick: "alice",
          user: "au",
          host: "ah.example.org",
          modes: "H@",
          realname: "Alice L",
        }),
      ]),
    );
    render(() => <WhoModal />);
    const rows = screen.getAllByTestId("who-modal-row");
    expect(rows).toHaveLength(1);
    const text = rows[0]?.textContent ?? "";
    expect(text).toContain("alice");
    expect(text).toContain("au@ah.example.org");
    // #176 — the raw 352 flags token ("H@") is NO LONGER dumped as-is; it is
    // decoded into human labels (see the decode test below).
    expect(text).not.toContain("H@");
    expect(text).toContain("Alice L");
  });

  // #176 — the raw 352 flags string (e.g. "H@") was dumped verbatim (grezzo).
  // Decode each flag char into a human label rendered as a per-flag colored
  // chip, client-side — mirroring the `whoPrefix` precedent (cic already reads
  // the modes string) + the WhoisCard tag-chip pattern. "H@" → here + chanop.
  it("decodes WHO flags into labeled, per-flag styled chips (#176)", () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "alice", modes: "H@" })]));
    render(() => <WhoModal />);
    const rowEl = screen.getByTestId("who-modal-row");
    // Decoded labels render (not the raw "H@" token).
    expect(rowEl.textContent).toContain("here");
    expect(rowEl.textContent).toContain("chanop");
    // Per-flag styled chips exist (reuse the WhoisCard tag-chip noun-pattern).
    expect(rowEl.querySelector(".who-modal-flag-tag-here")).not.toBeNull();
    expect(rowEl.querySelector(".who-modal-flag-tag-chanop")).not.toBeNull();
  });

  // #176 — an unknown/future flag char must NOT be dropped: it degrades to a
  // neutral chip showing the raw char (bahamut can emit flags grappa never
  // enumerates — the server passes the field through verbatim).
  it("degrades an unknown flag char to a neutral chip, never dropped (#176)", () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "alice", modes: "HZ" })]));
    render(() => <WhoModal />);
    const rowEl = screen.getByTestId("who-modal-row");
    expect(rowEl.querySelector(".who-modal-flag-tag-here")).not.toBeNull();
    const unknown = rowEl.querySelector(".who-modal-flag-tag-unknown");
    expect(unknown).not.toBeNull();
    expect(unknown?.textContent).toContain("Z");
  });

  // issue 2394 — the nick is a control AND the text a user copies, so it opts
  // back into selection past the sheet's modal-button carve-out.
  it("issue 2394 marks the nick button as copyable text", () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "alice", realname: "Alice Liddell" })]));
    render(() => <WhoModal />);
    const nick = screen.getByTestId("who-modal-row").querySelector(".who-modal-nick");
    expect(nick).toHaveClass(SELECTABLE_TEXT_CLASS);
  });

  // #176 — the realname (gecos) moves onto its OWN word-wrapping line, no
  // longer an inline sibling of nick/host on a single flex row (the h-scroll
  // root cause). Structural assertion: the realname lives in a distinct line
  // container that does NOT contain the nick button.
  it("renders the realname on its own line, separate from the nick (#176)", () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "alice", realname: "Alice Liddell" })]));
    render(() => <WhoModal />);
    const rowEl = screen.getByTestId("who-modal-row");
    const realnameLine = rowEl.querySelector(".who-modal-line-realname");
    const headLine = rowEl.querySelector(".who-modal-line-head");
    expect(realnameLine).not.toBeNull();
    expect(headLine).not.toBeNull();
    // The nick lives on the head line, NOT on the realname line.
    expect(headLine?.querySelector(".who-modal-nick")).not.toBeNull();
    expect(realnameLine?.querySelector(".who-modal-nick")).toBeNull();
    // The realname content lives on the realname line.
    expect(realnameLine?.querySelector(".who-modal-realname")).not.toBeNull();
  });

  it("renders one user (singular) for a single-row roster", () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "solo" })]));
    render(() => <WhoModal />);
    expect(screen.getByTestId("who-modal").textContent).toContain("#bofh — 1 person");
  });

  // #175 — the WHO realname (gecos) is arbitrary user free-text and carries
  // mIRC control bytes (colored / bold gecos). RED before the fix:
  // `{u.realname}` interpolates the raw string so the control bytes leak into
  // the DOM and no styled span exists. Only realname is free-text — nick,
  // flags, user@host, server, hops are identifiers and stay literal.
  it("renders mIRC formatting in the realname, never raw control bytes (#175)", () => {
    focusNetwork();
    // \x02 bold, \x0304 red, \x1f underline, \x0f reset — a colored gecos.
    setWhoReply(
      SLUG,
      roster([row({ nick: "alice", realname: "\x02Alice\x02 \x1fLiddell\x1f \x0304X\x0f" })]),
    );
    render(() => <WhoModal />);
    const rowEl = screen.getByTestId("who-modal-row");

    // realname routed through MircBody → styled spans.
    expect(rowEl.querySelector(".scrollback-mirc-bold")).not.toBeNull();
    expect(rowEl.querySelector(".scrollback-mirc-underline")).not.toBeNull();

    // The de-formatted visible text is present...
    expect(rowEl.textContent).toContain("Alice");
    expect(rowEl.textContent).toContain("Liddell");

    // ...and NO raw mIRC control byte leaks into the DOM.
    for (const byte of ["\x02", "\x03", "\x0f", "\x1f"]) {
      expect(rowEl.textContent).not.toContain(byte);
    }
  });

  it("omits the realname span when the server sent no realname", () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "alice", realname: null })]));
    render(() => <WhoModal />);
    expect(screen.getByTestId("who-modal-row").querySelector(".who-modal-realname")).toBeNull();
  });

  it("renders nothing when no roster is present for the active network", () => {
    focusNetwork();
    render(() => <WhoModal />);
    expect(screen.queryByTestId("who-modal")).not.toBeInTheDocument();
  });

  it("dismisses on the close button", () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "alice" })]));
    render(() => <WhoModal />);
    fireEvent.click(screen.getByLabelText("close who"));
    expect(screen.queryByTestId("who-modal")).not.toBeInTheDocument();
  });

  // #232 — Esc closes via the shared overlay stack (focus-independent), not a
  // per-dialog onKeyDown. runTopmostOverlayEscape is the exact verb the global
  // keydown listener invokes.
  it("closes on Escape via the shared overlay stack (focus-independent)", async () => {
    focusNetwork();
    setWhoReply(SLUG, roster([row({ nick: "alice" })]));
    render(() => <WhoModal />);
    await waitFor(() => expect(overlayEscapeDepth()).toBe(1));
    expect(runTopmostOverlayEscape()).toBe(true);
    await waitFor(() => expect(screen.queryByTestId("who-modal")).not.toBeInTheDocument());
  });

  // #272 — the WHO 352 flags field's `%` is OVERLOADED on azzurra bahamut
  // (src/m_who.c status grammar `[H|G] [*|%] [S] [@|%|+]`): position-2 `%`
  // is the umode +i (invisible) marker surfaced ONLY in the operator view,
  // position-4 `%` is the halfop channel-membership prefix. A plain +i
  // member (`H%`) is byte-identical to a real non-invisible halfop (`H%`) —
  // undecidable from the flags string alone. The pre-fix `whoPrefix` /
  // `decodeWhoFlags` used `.includes("%")`, so an operator's `/who #chan`
  // mislabeled every +i member as a halfop. The NAMES roster
  // (`membersByChannel`) is the authoritative, ircd-agnostic source of
  // channel membership; the flags string is only a positional fallback.
  describe("#272 — membership sigil is roster-authoritative, not %-scan", () => {
    afterEach(() => {
      // Clear the per-test roster seed so the (rosterless) tests above/below
      // keep hitting the positional-fallback path.
      seedFromTest(channelKey(SLUG, "#bofh"), []);
    });

    it("does NOT label a +i plain member as halfop when the roster says plain", () => {
      focusNetwork();
      seedFromTest(channelKey(SLUG, "#bofh"), [{ nick: "alice", modes: [] }]);
      // Operator-view WHO: bahamut emits "H%" for a +i member (invisible
      // marker at position 2), NOT a halfop. The roster is authoritative.
      setWhoReply(SLUG, roster([row({ nick: "alice", modes: "H%", channel: "#bofh" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-halfop")).toBeNull();
      expect(rowEl.querySelector(".nick-prefix-halfop")).toBeNull();
    });

    it("DOES label a member halfop when the roster carries the % prefix", () => {
      focusNetwork();
      seedFromTest(channelKey(SLUG, "#bofh"), [{ nick: "alice", modes: ["%"] }]);
      setWhoReply(SLUG, roster([row({ nick: "alice", modes: "H%", channel: "#bofh" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-halfop")).not.toBeNull();
      expect(rowEl.querySelector(".nick-prefix-halfop")).not.toBeNull();
      // ...and the SAME `%` must NOT also render an "invisible" chip: the roster
      // says halfop, so the token's lone `%` is membership, not the +i marker
      // (the collision, mislabeled the OTHER direction — code-review Finding 1).
      expect(rowEl.querySelector(".who-modal-flag-tag-invisible")).toBeNull();
    });

    it("does NOT render an invisible chip on a real halfop (non-oper view, H%)", () => {
      focusNetwork();
      // The non-oper WHO view never emits the +i marker, so every non-secure
      // halfop is `H%` — the roster (%) must claim that lone `%` as membership
      // so no bogus "invisible" chip appears on ordinary halfops.
      seedFromTest(channelKey(SLUG, "#bofh"), [{ nick: "hop", modes: ["%"] }]);
      setWhoReply(SLUG, roster([row({ nick: "hop", modes: "H%", channel: "#bofh" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-invisible")).toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-halfop")).not.toBeNull();
    });

    it("reconciles an invisible halfop (roster %, token H%%) as BOTH +i and halfop", () => {
      focusNetwork();
      // Two `%`: the roster claims one as halfop membership, the extra `%` is
      // the oper-view +i marker.
      seedFromTest(channelKey(SLUG, "#bofh"), [{ nick: "alice", modes: ["%"] }]);
      setWhoReply(SLUG, roster([row({ nick: "alice", modes: "H%%", channel: "#bofh" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-halfop")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-invisible")).not.toBeNull();
      expect(rowEl.querySelector(".nick-prefix-halfop")).not.toBeNull();
    });

    it("surfaces the +i invisible marker as its own chip, never dropped", () => {
      focusNetwork();
      seedFromTest(channelKey(SLUG, "#bofh"), [{ nick: "alice", modes: [] }]);
      setWhoReply(SLUG, roster([row({ nick: "alice", modes: "H%", channel: "#bofh" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-invisible")).not.toBeNull();
      expect(rowEl.textContent).toContain("invisible");
    });

    it("rosterless fallback: a lone trailing % reads as halfop membership, not +i", () => {
      focusNetwork();
      // No roster (WHO on a non-joined channel / WHO <nick|mask>): channel "*"
      // has no NAMES snapshot. Per the bahamut grammar the TRAILING status
      // glyph is membership, so a lone `%` is halfop (#272 option 2) — a lone
      // `%` is undecidable (halfop vs +i) without a roster, and inventing an
      // "invisible" chip would mislabel every ordinary rosterless halfop. Only
      // a NON-trailing `%` (next test) reads as +i.
      setWhoReply(SLUG, roster([row({ nick: "ghost", modes: "H%", channel: "*" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-halfop")).not.toBeNull();
      expect(rowEl.querySelector(".nick-prefix-halfop")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-invisible")).toBeNull();
    });

    it("positional fallback parses H*% as oper + halfop (trailing glyph is membership)", () => {
      focusNetwork();
      setWhoReply(SLUG, roster([row({ nick: "op", modes: "H*%", channel: "*" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-ircop")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-halfop")).not.toBeNull();
      expect(rowEl.querySelector(".nick-prefix-halfop")).not.toBeNull();
    });

    it("positional fallback parses H%@ as +i invisible + chanop, never halfop", () => {
      focusNetwork();
      setWhoReply(SLUG, roster([row({ nick: "hidden", modes: "H%@", channel: "*" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-invisible")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-chanop")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-halfop")).toBeNull();
      expect(rowEl.querySelector(".nick-prefix-op")).not.toBeNull();
    });

    it("decodes a secure member (HS@) as secure + chanop, S never lost or unknown", () => {
      focusNetwork();
      // Bahamut's grammar places `S` (TLS) BEFORE the trailing membership glyph
      // (`HS@`, not `H@S`); the membership-agnostic secure scan + trailing-glyph
      // membership decode both hold, so `S` never mis-buckets into "unknown".
      setWhoReply(SLUG, roster([row({ nick: "tls", modes: "HS@", channel: "*" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-secure")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-chanop")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-unknown")).toBeNull();
      expect(rowEl.querySelector(".nick-prefix-op")).not.toBeNull();
    });

    it("reconciles a secure halfop (roster %, token HS%) as secure + halfop, not +i", () => {
      focusNetwork();
      seedFromTest(channelKey(SLUG, "#bofh"), [{ nick: "alice", modes: ["%"] }]);
      setWhoReply(SLUG, roster([row({ nick: "alice", modes: "HS%", channel: "#bofh" })]));
      render(() => <WhoModal />);
      const rowEl = screen.getByTestId("who-modal-row");
      expect(rowEl.querySelector(".who-modal-flag-tag-secure")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-halfop")).not.toBeNull();
      expect(rowEl.querySelector(".who-modal-flag-tag-invisible")).toBeNull();
    });
  });
});
