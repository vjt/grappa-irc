import { fireEvent, render, screen, waitFor } from "@solidjs/testing-library";
import { afterEach, describe, expect, it } from "vitest";
import LinksModal from "../LinksModal";
import type { LinksEntry, LinksReply } from "../lib/api";
import { dismissLinksModal, setLinksReply } from "../lib/linksModal";
import {
  __resetForTest,
  overlayEscapeDepth,
  runTopmostOverlayEscape,
} from "../lib/overlayScrollLock";
import { setSelectedChannel } from "../lib/selection";

// #238 — LinksModal renders the buffered /links topology (parsed 364/365
// `links_bundle`) as an interactive radial SVG map for the ACTIVE network:
// one <g data-testid="links-modal-node"> per server, one <line> per parent
// edge, a "network map — N servers" heading, a node-detail footer on
// select, and a dismiss on × / Esc. An EMPTY bundle opens the "hides
// topology" empty state. The geometry itself is unit-tested in
// linksLayout.test.ts; this file covers the render + interaction contract.

const SLUG = "azzurra";

const linkEntry = (over: Partial<LinksEntry>): LinksEntry => ({
  server: "irc.test.org",
  linked_to: null,
  hopcount: null,
  description: null,
  ...over,
});

// #513a — `mask` defaults to null (the bare full-mesh request, the common
// case); pass a mask to exercise the "matched nothing" empty-state split.
const reply = (entries: LinksEntry[], mask: string | null = null): LinksReply => ({
  network: SLUG,
  mask,
  entries,
});

// A canonical three-server topology: hub (root, self-link) → mid → leaf.
const tripleReply = (): LinksReply =>
  reply([
    linkEntry({
      server: "hub.test.org",
      linked_to: "hub.test.org",
      hopcount: 0,
      description: "the hub",
    }),
    linkEntry({
      server: "mid.test.org",
      linked_to: "hub.test.org",
      hopcount: 1,
      description: "a middle",
    }),
    linkEntry({
      server: "leaf.test.org",
      linked_to: "mid.test.org",
      hopcount: 2,
      description: "a leaf",
    }),
  ]);

const focusNetwork = (): void =>
  setSelectedChannel({ networkSlug: SLUG, channelName: "$server", kind: "server" });

const nodeEls = (): HTMLElement[] => screen.getAllByTestId("links-modal-node");
const nodeFor = (server: string): HTMLElement | undefined =>
  nodeEls().find((el) => el.getAttribute("data-server") === server);

describe("LinksModal (#238)", () => {
  afterEach(() => {
    dismissLinksModal(SLUG);
    setSelectedChannel(null);
    __resetForTest();
  });

  it("renders the map with one node per server and one edge per parent link", () => {
    focusNetwork();
    setLinksReply(SLUG, tripleReply());
    const { container } = render(() => <LinksModal />);

    expect(screen.getByTestId("links-modal")).toBeInTheDocument();
    expect(screen.getByTestId("links-modal-svg")).toBeInTheDocument();
    // Three servers → three nodes, two parent edges (a tree of N nodes has
    // N-1 edges).
    expect(nodeEls()).toHaveLength(3);
    expect(container.querySelectorAll(".links-modal-edge")).toHaveLength(2);
  });

  it("renders the server-count heading (plural for a multi-server net)", () => {
    focusNetwork();
    setLinksReply(SLUG, tripleReply());
    render(() => <LinksModal />);
    expect(screen.getByTestId("links-modal").textContent).toContain("network map — 3 servers");
  });

  it("renders the singular heading for a lone server", () => {
    focusNetwork();
    setLinksReply(SLUG, reply([linkEntry({ server: "solo", linked_to: "solo", hopcount: 0 })]));
    render(() => <LinksModal />);
    expect(screen.getByTestId("links-modal").textContent).toContain("network map — 1 server");
    expect(nodeEls()).toHaveLength(1);
  });

  it("opens the detail footer on node click, showing server, hops and uplink", () => {
    focusNetwork();
    setLinksReply(SLUG, tripleReply());
    render(() => <LinksModal />);
    // No detail until a node is selected.
    expect(screen.queryByTestId("links-modal-detail")).not.toBeInTheDocument();

    const mid = nodeFor("mid.test.org");
    expect(mid).toBeDefined();
    fireEvent.click(mid as HTMLElement);

    const detail = screen.getByTestId("links-modal-detail");
    expect(detail.textContent).toContain("mid.test.org");
    expect(detail.textContent).toMatch(/1 hop(?!s)/);
    // The uplink arrow shows the reconstructed parent (the raw linked_to).
    expect(detail.textContent).toContain("hub.test.org");
  });

  // #238 — the heading counts RECONSTRUCTED nodes, not raw wire entries: a
  // de-duped double-364 (last-write-wins in buildTree) must not over-report.
  it("counts de-duped nodes in the heading, not raw entries", () => {
    focusNetwork();
    setLinksReply(
      SLUG,
      reply([
        linkEntry({ server: "hub", linked_to: "hub", hopcount: 0 }),
        linkEntry({ server: "leaf", linked_to: "hub", hopcount: 1, description: "first" }),
        linkEntry({ server: "leaf", linked_to: "hub", hopcount: 1, description: "second" }),
      ]),
    );
    render(() => <LinksModal />);
    // Three wire entries, but "leaf" de-dupes → two rendered nodes.
    expect(nodeEls()).toHaveLength(2);
    expect(screen.getByTestId("links-modal").textContent).toContain("network map — 2 servers");
  });

  // #238 — the component is permanently mounted (only the <Show> body unmounts),
  // so a fresh /links replacing the topology must RESET the stale selection —
  // else the detail footer would show a node from the previous layout.
  it("clears the selected-node detail when the topology is replaced", async () => {
    focusNetwork();
    setLinksReply(SLUG, tripleReply());
    render(() => <LinksModal />);
    fireEvent.click(nodeFor("mid.test.org") as HTMLElement);
    expect(screen.getByTestId("links-modal-detail")).toBeInTheDocument();

    // A fresh /links for the same network replaces the topology.
    setLinksReply(SLUG, reply([linkEntry({ server: "solo", linked_to: "solo", hopcount: 0 })]));
    await waitFor(() => expect(screen.queryByTestId("links-modal-detail")).not.toBeInTheDocument());
  });

  it("renders the restricted empty state (no svg) for a null-mask (full-mesh) empty topology", () => {
    focusNetwork();
    setLinksReply(SLUG, reply([]));
    render(() => <LinksModal />);
    expect(screen.getByTestId("links-modal")).toBeInTheDocument();
    expect(screen.getByTestId("links-modal-empty")).toBeInTheDocument();
    expect(screen.getByTestId("links-modal-empty")).toHaveAttribute(
      "data-empty-reason",
      "restricted",
    );
    expect(screen.getByTestId("links-modal-empty").textContent).toContain(
      "this network hides its topology",
    );
    // The SVG canvas + nodes are absent — the empty state replaces them.
    expect(screen.queryByTestId("links-modal-svg")).not.toBeInTheDocument();
    expect(screen.queryAllByTestId("links-modal-node")).toHaveLength(0);
  });

  // #513a — an empty bundle WITH a mask means the mask matched nothing
  // (e.g. `/links all` → bare 365, zero 364), NOT a restricted topology.
  // Pre-#513 this lied with "this network hides its topology".
  it("renders the matched-nothing empty state for a masked empty topology", () => {
    focusNetwork();
    setLinksReply(SLUG, reply([], "all"));
    render(() => <LinksModal />);
    expect(screen.getByTestId("links-modal-empty")).toHaveAttribute(
      "data-empty-reason",
      "no-match",
    );
    const text = screen.getByTestId("links-modal-empty").textContent ?? "";
    expect(text).toContain("no server matches");
    expect(text).toContain("all");
    // NOT the restricted-topology copy — that would be the pre-#513 lie.
    expect(text).not.toContain("hides its topology");
    expect(screen.queryByTestId("links-modal-svg")).not.toBeInTheDocument();
  });

  it("renders nothing when no topology is buffered for the active network", () => {
    focusNetwork();
    render(() => <LinksModal />);
    expect(screen.queryByTestId("links-modal")).not.toBeInTheDocument();
  });

  it("renders nothing when the buffered topology belongs to a DIFFERENT network", () => {
    // Bundle stored under another slug; the active network has none → closed.
    setLinksReply("libera", tripleReply());
    focusNetwork();
    render(() => <LinksModal />);
    expect(screen.queryByTestId("links-modal")).not.toBeInTheDocument();
  });

  it("dismisses on the close button (drops the store entry)", () => {
    focusNetwork();
    setLinksReply(SLUG, tripleReply());
    render(() => <LinksModal />);
    fireEvent.click(screen.getByLabelText("close links"));
    expect(screen.queryByTestId("links-modal")).not.toBeInTheDocument();
  });

  // #232 — Esc closes via the shared overlay stack (focus-independent), the
  // exact verb the global keydown listener invokes.
  it("closes on Escape via the shared overlay stack (focus-independent)", async () => {
    focusNetwork();
    setLinksReply(SLUG, tripleReply());
    render(() => <LinksModal />);
    await waitFor(() => expect(overlayEscapeDepth()).toBe(1));
    expect(runTopmostOverlayEscape()).toBe(true);
    await waitFor(() => expect(screen.queryByTestId("links-modal")).not.toBeInTheDocument());
  });
});
