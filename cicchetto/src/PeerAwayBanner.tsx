import { type Component, Show } from "solid-js";
import { atKey } from "./lib/byKey";
import { casemappingForSlug } from "./lib/casemapping";
import { rich, t } from "./lib/i18n";
import { normalizeNick } from "./lib/nickEquals";
import { dismissPeerAway, peerAwayBySlug } from "./lib/peerAway";
import NickText from "./NickText";

// P-0b — peer-away banner. Renders inline at the top of the scrollback
// pane when:
//   * the selected window is a DM window (channel name == peer nick), and
//   * `peerAwayBySlug()[networkSlug]` holds an entry for the folded peer.
//
// Triggered by upstream's standalone 301 RPL_AWAY when the operator
// /msg'd an away peer. Per `feedback_no_localized_strings_server_side`
// the human "is away" framing is built here from the server-emitted
// (peer, message) pair.
//
// Operator dismisses via the × button. Server fires one event per
// upstream 301; cic store replaces last-write-wins, so re-/msg'ing
// the same away peer simply updates the visible message.

export type Props = {
  networkSlug: string;
  peer: string;
};

const PeerAwayBanner: Component<Props> = (props) => {
  const message = (): string | undefined => {
    const peerKey = normalizeNick(props.peer, casemappingForSlug(props.networkSlug));
    return atKey(peerAwayBySlug()[props.networkSlug], peerKey);
  };

  return (
    <Show when={message()}>
      {(msg) => (
        <div class="peer-away-banner" data-testid="peer-away-banner">
          <span class="peer-away-banner-label">
            {rich("peerAwayBanner.away", {
              nick: <NickText nick={props.peer} extraClass="peer-away-banner-peer" />,
              message: <span class="peer-away-banner-message">{msg()}</span>,
            })}
          </span>
          <button
            type="button"
            class="peer-away-banner-close"
            aria-label={t("peerAwayBanner.dismissAwayNoticeAria")}
            onClick={() => dismissPeerAway(props.networkSlug, props.peer)}
          >
            ×
          </button>
        </div>
      )}
    </Show>
  );
};

export default PeerAwayBanner;
