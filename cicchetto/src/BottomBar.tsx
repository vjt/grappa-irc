import { type Component, createEffect, For, on } from "solid-js";
import CloseButton from "./CloseButton";
import { channelKey } from "./lib/channelKey";
import { encryptedChatsFor } from "./lib/encryptedChats";
import { closeEncryptedWindow, encryptedWindowSelected } from "./lib/encryptedWindow";
import { t } from "./lib/i18n";
import { channelsBySlug, networks } from "./lib/networks";
import { queryWindowsByNetwork } from "./lib/queryWindows";
import { requestScrollToBottom } from "./lib/scrollToBottomCommand";
import { isActiveSelection, selectedChannel, setSelectedChannel } from "./lib/selection";
import { closeQueryWindow, confirmDisconnectNetwork, confirmLeaveChannel } from "./lib/windowClose";
import type { WindowKind } from "./lib/windowKinds";
import { encryptedWindowName, SERVER_WINDOW_NAME } from "./lib/windowKinds";
import NickText from "./NickText";
import WindowBadges, { EncryptedUnreadBadge } from "./WindowBadges";

// BottomBar: mobile-only window picker rendered UNDER ComposeBox.
//
// Spec #10 mobile layout. Horizontally scrollable strip with per-network
// sections. Ordering within each network: server (header) → channels →
// queries. Reuses the same data stores as Sidebar (networks(),
// channelsBySlug(), queryWindowsByNetwork()) and the same selection verb
// (setSelectedChannel). One feature, one code path — total consistency.
// Close × helpers are shared with Sidebar via lib/windowClose.ts.
//
// UX-6-E (2026-05-21) — the per-network header IS the server-window
// entry. Pre-fix narrow rendered TWO entries per network: a passive
// `.bottom-bar-network-chip` span + a standalone `.bottom-bar-tab`
// labelled "Server". That diverged from wide mode, where the
// `.sidebar-network-header` row IS the clickable server-window selector
// (kind = "server"). Narrow now mirrors wide STRUCTURALLY: one clickable
// header per network. (#71 INC-1 removed the sidebar header's leading ⚙️
// to kill its reverse-indent; BottomBar keeps its own ⚙️ header glyph —
// the narrow bar isn't reverse-indented, so the glyphs intentionally
// differ until/unless a later #71 increment reconciles them.) The
// disconnect × sibling matches the wide-mode UX-4-D affordance (visitor
// = quit-all / registered = park-one).
//
// Horizontal scroll: overflow-x: auto on .bottom-bar; native touch
// momentum via the browser default. Active-tab auto-scroll-into-view
// fires via createEffect on selectedChannel.
//
// Display gating: Shell renders <BottomBar /> ONLY inside the mobile JSX
// branch (isMobile() === true), so no CSS display:none guard is needed
// inside this component.

export type Props = {
  onSelect?: () => void;
};

const BottomBar: Component<Props> = (props) => {
  let navRef: HTMLDivElement | undefined;

  const isSelected = (slug: string, name: string): boolean => {
    const s = selectedChannel();
    return s !== null && s.networkSlug === slug && s.channelName === name;
  };

  const handleClick = (slug: string, name: string, kind: WindowKind) => {
    const target = { networkSlug: slug, channelName: name, kind };
    // #243 — mirror Sidebar: re-tapping the ALREADY-active tab jumps the
    // scrollback to the newest message; a tab SWITCH is unchanged.
    if (isActiveSelection(target)) requestScrollToBottom();
    setSelectedChannel(target);
    props.onSelect?.();
  };

  // Auto-scroll the selected tab into view when selection changes. The
  // bottom-bar is horizontal-scroll only, so we only ever touch scrollLeft —
  // never the page's vertical scroll.
  //
  // #327 — this stacks TWO fixes:
  //
  //   1. DEFER (5d44b7f8). Selecting a window zeroes its unread/mention
  //      badges in the SAME reactive flush (selection.ts perChannelUnread
  //      reads selectedChannel), so `.bottom-bar-msg-unread` /
  //      `.bottom-bar-mention` spans unmount and the tab's width changes,
  //      reflowing the strip. Reading geometry synchronously sees STALE
  //      pre-reflow widths. So we defer via the codebase double-rAF idiom
  //      (ScrollbackPane.tsx ~:1569): the first rAF lands in the next frame's
  //      pre-layout phase, the second guarantees layout has settled. We
  //      RE-QUERY `.bottom-bar-tab.selected` INSIDE the deferred callback so
  //      it resolves against the settled DOM, not a ref captured pre-reflow.
  //
  //   2. STICKY-HEADER-AWARE scroll (#327 reopen, 2026-07-20). The network
  //      header is `position: sticky; left: 0; z-index: 1` (#260), pinned to
  //      the scroller's leading edge. `scrollIntoView({inline:"nearest"})`
  //      brings the tab flush to that same edge — i.e. UNDER the pinned
  //      header — so it stays occluded; scrollIntoView has no notion of the
  //      sticky offset. Instead compute scrollLeft manually: the visible
  //      region EXCLUDING the pinned header is [scrollerLeft + headerWidth,
  //      scrollerRight]; nudge scrollLeft only far enough to bring the tab's
  //      near edge to that boundary (left-occluded → reveal past the header;
  //      right-overflow → reveal at the right edge). Already-visible tabs
  //      (delta 0) don't scroll.
  //
  // ALL selection changes (sidebar tap, Alt+A, Ctrl+N, tab tap) funnel
  // through selectedChannel, so this one effect covers every trigger.
  //
  // Guard: jsdom implements neither scrollTo nor layout; the typeof guard +
  // zero-geometry no-op keep tests from weakening production behavior.
  createEffect(
    on(selectedChannel, () => {
      if (!navRef) return;
      const scroller = navRef;
      requestAnimationFrame(() =>
        requestAnimationFrame(() => {
          if (typeof scroller.scrollTo !== "function") return;
          const selected = scroller.querySelector<HTMLElement>(".bottom-bar-tab.selected");
          if (!selected) return;
          const header = selected
            .closest(".bottom-bar-network")
            ?.querySelector<HTMLElement>(".bottom-bar-network-header");
          const scRect = scroller.getBoundingClientRect();
          const tabRect = selected.getBoundingClientRect();
          // The target can itself BE the sticky header (the server-window
          // tab IS `.bottom-bar-network-header`). It is its own occluder —
          // never subtract its own width, or selecting it jerks the strip
          // left by headerWidth.
          const headerWidth =
            header && header !== selected ? header.getBoundingClientRect().width : 0;
          const visibleLeft = scRect.left + headerWidth;
          let delta = 0;
          if (tabRect.left < visibleLeft) {
            delta = tabRect.left - visibleLeft; // occluded under the sticky header
          } else if (tabRect.right > scRect.right) {
            delta = tabRect.right - scRect.right; // clipped off the right edge
          }
          // Ignore sub-pixel deltas — a fractional getBoundingClientRect diff
          // must not fire a smooth-scroll animation for a visually-zero move.
          if (Math.abs(delta) >= 1) {
            scroller.scrollTo({ left: scroller.scrollLeft + delta, behavior: "smooth" });
          }
        }),
      );
    }),
  );

  return (
    <div class="bottom-bar" role="tablist" ref={navRef}>
      <For each={networks()}>
        {(network) => {
          const headerKey = channelKey(network.slug, SERVER_WINDOW_NAME);
          return (
            <div class="bottom-bar-network">
              {/* Network header = clickable server-window entry.
                  Mirrors `.sidebar-network-header` on desktop: emoji + slug
                  + unread/event/mention badges. The chip itself is now a
                  button (the standalone "Server" tab is gone). */}
              <button
                type="button"
                role="tab"
                class="bottom-bar-tab bottom-bar-network-header"
                classList={{ selected: isSelected(network.slug, SERVER_WINDOW_NAME) }}
                data-network-slug={network.slug}
                onClick={() => handleClick(network.slug, SERVER_WINDOW_NAME, "server")}
              >
                <span class="bottom-bar-network-emoji" aria-hidden="true">
                  ⚙️
                </span>
                <span class="bottom-bar-network-name">{network.slug}</span>
                <WindowBadges channelKey={headerKey} variant="bottom-bar" />
              </button>
              {/* Disconnect × — sibling of the header, same flat-flex
                  discipline as channel/query closes (post-UX-3-DEC).
                  Routes through disconnectNetwork → quitAll for visitors,
                  PATCH-one for registered users. #195: the most destructive
                  close — gated behind an explicit "Disconnect from <slug>?"
                  confirm modal so an accidental tap can't nuke the network. */}
              <CloseButton
                class="bottom-bar-close"
                ariaLabel={t("bottomBar.disconnectAria", { network: network.slug })}
                onConfirm={() => confirmDisconnectNetwork(network.slug)}
              />

              {/* Channel windows */}
              <For each={channelsBySlug()?.[network.slug] ?? []}>
                {(channel) => {
                  const key = channelKey(network.slug, channel.name);
                  return (
                    <>
                      <button
                        type="button"
                        role="tab"
                        class="bottom-bar-tab bottom-bar-tab-with-close"
                        classList={{
                          selected: isSelected(network.slug, channel.name),
                          parted: !channel.joined,
                        }}
                        data-window-name={channel.name}
                        onClick={() => handleClick(network.slug, channel.name, "channel")}
                      >
                        {channel.name}
                        <WindowBadges channelKey={key} variant="bottom-bar" />
                      </button>
                      <CloseButton
                        class="bottom-bar-close"
                        ariaLabel={t("bottomBar.closeAria", { name: channel.name })}
                        onConfirm={() => confirmLeaveChannel(network.slug, channel.name)}
                      />
                    </>
                  );
                }}
              </For>

              {/* #902 — the `:invited` tab that used to sit here is GONE.
                  It was the BottomBar's ONLY pseudo-row content (#71 INC-3
                  deliberately narrowed the bar to that one slice, the bar
                  being space-scarce), and an inbound INVITE is now announced
                  by the stacked top banner with its own [Join] — a surface
                  that already renders on both form factors, which is why
                  mobile needs no replacement row.
                  `navPseudoChannelsForNetwork` returns [] on mobile now, so
                  the archive keeps subtracting exactly what is drawn (#402's
                  invariant) with no filter open-coded here. */}

              {/* Query (DM) windows */}
              <For each={queryWindowsByNetwork()[network.id] ?? []}>
                {(qw) => {
                  const key = channelKey(network.slug, qw.targetNick);
                  return (
                    <>
                      <button
                        type="button"
                        role="tab"
                        class="bottom-bar-tab bottom-bar-tab-with-close"
                        classList={{ selected: isSelected(network.slug, qw.targetNick) }}
                        data-window-name={qw.targetNick}
                        onClick={() => handleClick(network.slug, qw.targetNick, "query")}
                      >
                        <NickText nick={qw.targetNick} extraClass="bottom-bar-tab-nick" />
                        <WindowBadges channelKey={key} variant="bottom-bar" />
                      </button>
                      <CloseButton
                        class="bottom-bar-close"
                        ariaLabel={t("bottomBar.closeDmAria", { nick: qw.targetNick })}
                        onConfirm={() => closeQueryWindow(network.id, qw.targetNick)}
                      />
                    </>
                  );
                }}
              </For>

              {/* issue 2430 — encrypted query windows (see the Sidebar twin). */}
              <For each={encryptedChatsFor(network.slug)}>
                {(chat) => (
                  <>
                    <button
                      type="button"
                      role="tab"
                      class="bottom-bar-tab bottom-bar-tab-with-close"
                      classList={{ selected: encryptedWindowSelected(network.slug, chat.key) }}
                      data-window-name={encryptedWindowName(chat.nick)}
                      onClick={() =>
                        handleClick(network.slug, encryptedWindowName(chat.nick), "encrypted")
                      }
                    >
                      <span class="encrypted-marker" aria-hidden="true">
                        🔒
                      </span>
                      <NickText nick={chat.nick} extraClass="bottom-bar-tab-nick" />
                      <span class="sr-only"> {t("bottomBar.encrypted")}</span>
                      <EncryptedUnreadBadge
                        networkSlug={network.slug}
                        nick={chat.nick}
                        count={chat.unread}
                        variant="bottom-bar"
                      />
                    </button>
                    <CloseButton
                      class="bottom-bar-close"
                      ariaLabel={t("bottomBar.closeEncryptedQueryAria", { nick: chat.nick })}
                      onConfirm={() => closeEncryptedWindow(network.slug, chat.nick)}
                    />
                  </>
                )}
              </For>
            </div>
          );
        }}
      </For>
    </div>
  );
};

export default BottomBar;
