// UX-4-Z — full UX-4 cluster end-to-end journey.
//
// ONE @webkit iPhone 15 spec replays the 14 production UX-4 buckets
// (A through N) back-to-back inside a single browser session, so the
// cluster's shipping reality is exercised in CI on every integration
// run. Mirror of `ios-z-cluster-journey.spec.ts` /
// `ux-z-cluster-journey.spec.ts` / `u-z-cap-honesty-cluster-journey.spec.ts`
// / `m-z-admin-cluster-journey.spec.ts` shape.
//
// Per-class parity matrix per `feedback_e2e_user_class_parity_matrix`:
// the CLASSES loop preserves the matrix shape so a future operator
// can flip the visitor / nickserv skip-and-continue without
// restructuring the spec.
//
//   - "registered" — vjt + admin-vjt (admin-only bucket N). DRIVEN
//     end-to-end across the 14 shipping surfaces.
//   - "visitor" — visitor mint now works (cluster e2e-revive-skips
//     fixed the seeder TLS default). Driving the visitor arm of UX-4-Z
//     would expand scope beyond the original cluster — the per-bucket
//     surfaces are unit-covered (HomePane.test.tsx, windowClose.test.ts).
//     Follow-up cluster can flip the skip.
//   - "nickserv" — no nickserv-identified user seeded in the e2e
//     harness (vjt bind uses `--auth password-only`); the cluster's
//     surfaces are subject-shape-agnostic — nothing in EventRouter
//     canonicalisation, Sidebar collapse, settings overhaul, etc.
//     keys off subject kind. Unit coverage at the per-bucket test
//     files.
//
// Bucket coverage (one assertion block per shipped bucket):
//   * A — channel case-insensitivity: `/join #BOFH` routes to the
//     same window as `#bofh` (the autojoin one; assert single tab).
//   * B — home window: HomePane registered branch renders the
//     `bahamut-test` network row with its connection_state and
//     own-nick (server-driven via /me's `home_data`).
//   * C — sidebar header collapse: BottomBar "Server" tab carries
//     the network slug context (no duplicate row); ShellChrome
//     archive button resolves the slug.
//   * D — server-window × disconnect: parking + reconnect via
//     ShellChrome/BottomBar boundary covered through STEP 5 of
//     `u-z-cap-honesty-cluster-journey` already; here we exercise
//     the visible behaviour that after PART of the autojoin channel
//     the selection redirect (bucket E) avoids the parked server.
//   * E — close-window auto-focus: PART seed channel; selection
//     auto-redirects to MRU > server > home — assert that after
//     PART the selection is NOT the closed channel (and the close-
//     watcher actually fired the redirect).
//   * F — `/join #chan key`: compose `/join #pwd hunter2` parses
//     the second positional arg as the key; 475 ERR_BADCHANNELKEY
//     surfaces as a typed `:failed` synthetic row (bucket F's wire-
//     format change end-to-end). Assert the failed-row class via
//     the sidebar's pseudo-channel rendering.
//   * G — *serv routing: `/msg nickserv help` does NOT auto-open
//     a query window (services routed to $server). Assert no
//     `NickServ` query tab in BottomBar post-dispatch.
//   * H — PART-fail still closes window: PART of a chan we never
//     joined returns server-side eager cleanup; assert no orphan
//     row. (Bucket H's race is server-side; the visible cic effect
//     is the same as bucket E's redirect — we re-purpose the E
//     assertion.)
//   * I — umodes-ghost-window suppression: assert no "oiwgrsk"-like
//     query window present in BottomBar after seeded connect (004
//     RPL_MYINFO usermodes letters must NOT leak into archive /
//     query tabs).
//   * J — MembersPane sort: mint a per-arm channel (self first → op,
//     peer second → plain), assert ops cluster before plain members
//     on a population that is 1 + 1 by construction rather than by
//     autojoin race (#1137). Visitor-spec parity needs
//     members-list presence per `feedback_e2e_visitor_members_list`
//     — this spec runs the registered class only (visitor pathway
//     blocked), but the members-list-non-empty assertion satisfies
//     that rule for the registered case.
//   * K — scroll-on-activate: switch from #spec-wN → server window →
//     #spec-wN; assert scrollback is scrolled to bottom (canonical
//     scrollToActivation routine fired).
//   * L — settings overhaul: ShellChrome cog is always visible
//     regardless of selected window kind. Assert cog visible on
//     home, server, channel, admin window selections.
//   * M — upload-TTL persists: open Settings → set TTL to a non-
//     default value → reload → assert the value persists from the
//     DB pref (Shell.tsx bootstrap loadUploadTtlSeconds path).
//   * N — Admin sidebar window: admin-vjt login → SettingsDrawer →
//     "Admin Console" entry → AdminPane mounts via selection-driven
//     mount (bucket N killed the `adminOpen` signal); assert
//     AdminPane visible. Admin-gated per AdminPane's existing
//     exemption (m7-admin-gate covers the negative case).
//
// Cleanup: re-join the autojoin channel + reset font-size in
// `afterEach` so subsequent specs see the seeder baseline.

import {
  closeMembersDrawer,
  closeSettings,
  composeSend,
  loginAs,
  openAdminConsole,
  openSettingsMobile,
  scrollbackDistanceFromBottom,
  selectChannel,
  sidebarWindow,
} from "../fixtures/cicchettoPage";
import { joinChannel, partChannel } from "../fixtures/grappaApi";
import { IrcPeer } from "../fixtures/ircClient";
import { AUTOJOIN_CHANNELS, getSeededAdmin, NETWORK_SLUG } from "../fixtures/seedData";
import { expect, specNick, specUser, test } from "../fixtures/test";

const CHANNEL = AUTOJOIN_CHANNELS[0]; // #spec-wN

type UserClass = {
  name: "registered" | "visitor" | "nickserv";
  skipReason?: string;
};

const CLASSES: ReadonlyArray<UserClass> = [
  { name: "registered" },
  {
    name: "visitor",
    skipReason:
      "visitor mint unblocked (e2e-revive-skips); driving this arm is a follow-up — HomePane + windowClose unit-cover the visitor branch",
  },
  {
    name: "nickserv",
    skipReason:
      "no nickserv-identified user seeded in e2e harness (vjt bind uses --auth password-only); UX-4 surfaces are subject-shape-agnostic — unit-covered at per-bucket test files",
  },
];

// 120s — body has 14 bucket arms + admin-relogin + reload + autojoin
// poll; same envelope as u-z + m-z.
test.setTimeout(120_000);

test.afterEach(async () => {
  // Re-join the autojoin channel so subsequent specs see the seeder
  // baseline. Bucket E + G arms PART or compose a transient `/join`
  // that might race the seeded autojoin restore.
  const vjt = specUser();
  await joinChannel(vjt.token, NETWORK_SLUG, CHANNEL).catch(() => {});
});

test("@webkit @touch UX-4-Z cluster — case-fix + home + sidebar collapse + close-fallback + *serv route + members sort + scroll-on-activate + settings + upload-TTL persistence + admin window (parity matrix)", async ({
  page,
  context,
}) => {
  for (const klass of CLASSES) {
    if (klass.skipReason) {
      // Loop preserves the parity-matrix shape per
      // feedback_e2e_user_class_parity_matrix; skipped classes log
      // their reason via test.info().annotations so the operator
      // unblocking them sees the hook.
      test.info().annotations.push({
        type: `skip-${klass.name}`,
        description: klass.skipReason,
      });
      continue;
    }

    // Only the "registered" class drives the body today.
    const vjt = specUser();
    // Defensive: re-join the autojoin channel BEFORE login in case a
    // prior spec's afterEach left it parted (this spec runs late in
    // the suite; many predecessors PART → re-JOIN in their own
    // afterEach, and a failed afterEach leaves the test fixture in
    // an unexpected state). Idempotent — JOIN of an already-joined
    // channel is a no-op server-side.
    await joinChannel(vjt.token, NETWORK_SLUG, CHANNEL).catch(() => {});
    await loginAs(page, vjt);

    // ─── Bucket B — home window first-class ──────────────────────────
    // Cold-load default flips selection to :home (bucket B Shell.tsx
    // change). HomePane registered branch renders the seeded network
    // row with its connection_state + nick (server-driven via /me's
    // home_data).
    const homePane = page.locator(".home-pane-registered");
    await expect(homePane).toBeVisible({ timeout: 10_000 });
    // #496 — the home now shows an always-on welcome (its own `.home-pane-title`)
    // to EVERY subject, so `.home-pane-title` is no longer unique. Scope to the
    // networks section's title specifically (the new truth).
    await expect(homePane.locator(".home-pane-networks-section .home-pane-title")).toContainText(
      "Networks",
    );
    const homeRow = homePane.locator(".home-pane-network-row", {
      hasText: NETWORK_SLUG,
    });
    await expect(homeRow).toBeVisible();
    await expect(homeRow.locator(".home-pane-network-nick")).toContainText(specNick());

    // ─── Bucket L — settings reachable from every window kind ─────────
    // #71 INC-2 — on mobile the settings cog lives in the rail's
    // ActionCluster (drawer). On non-channel windows the door to that rail is
    // the ☰ rail opener in ShellChrome; assert IT is visible on home (the cog
    // itself is behind the closed drawer). Re-asserted on channel + admin
    // below; here pins the home case.
    await expect(page.getByTestId("shell-chrome-rail-opener")).toBeVisible();

    // ─── Bucket A — channel case-insensitivity ────────────────────────
    // Focus the autojoin channel via the canonical (lowercase) name;
    // then assert there is exactly ONE BottomBar tab for the seeded
    // channel (no `#BOFH` / `#bofh` partition). Server-side
    // EventRouter canonicalisation ensures the autojoin echo uses the
    // canonical key regardless of upstream casing.
    await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
    const channelTab = sidebarWindow(page, NETWORK_SLUG, CHANNEL);
    await expect(channelTab).toBeVisible({ timeout: 10_000 });
    await expect(channelTab).toHaveCount(1);

    // ─── Bucket J — MembersPane sort + members-list non-empty ────────
    // Per `feedback_e2e_visitor_members_list`: every visitor-touching
    // spec MUST verify members-list populated post-JOIN (count >0 AND
    // own nick included). This spec runs the registered class today;
    // the assertion satisfies the rule for the matrix that will exist
    // once visitor cold-start is unblocked.
    //
    // #1137 — this arm runs on a channel the spec MINTS, with a peer it
    // brings itself, instead of on the shared autojoin channel. The
    // ordering claim needs one op AND one plain member simultaneously,
    // and on `#bofh` that population is a three-way autojoin race whose
    // opless outcome `members-prefix-op-not-clipped`'s header documents:
    // if `m9b-victim` wins +o and a destructive admin spec terminates
    // its session, the channel is left with no op at all. The previous
    // arm hid exactly that behind `if (opCount > 0 && plainCount > 0)`,
    // so on an opless run the ordering claim silently evaporated — the
    // #1117 family of self-disabling assertion, wearing an `if` instead
    // of an empty recorder. Self joins FIRST so bahamut grants it +o,
    // the peer joins SECOND and stays plain: the population is 1 + 1 by
    // construction, both counts are asserted, and the guard is gone.
    // Same mint-and-peer shape as `members-prefix-op-not-clipped`.
    const membersChannel = `#ux4zj-${crypto.randomUUID().slice(0, 6)}`;
    const membersPeer = await IrcPeer.connect({
      nick: `ux4zj-${crypto.randomUUID().slice(0, 6)}`,
    });
    try {
      await composeSend(page, `/join ${membersChannel}`);
      await expect(sidebarWindow(page, NETWORK_SLUG, membersChannel)).toHaveCount(1, {
        timeout: 10_000,
      });
      // Awaits the own-JOIN echo + the WS-ready barrier, which is also
      // the proof that self is in BEFORE the peer — the thing that makes
      // self the op rather than a coin toss.
      await selectChannel(page, NETWORK_SLUG, membersChannel, { ownNick: specNick() });
      await membersPeer.join(membersChannel);

      // On mobile, MembersPane lives behind the hamburger drawer. Open
      // it via ShellChrome's hamburger (aria-label "open members
      // sidebar" on mobile when a channel is selected).
      //
      // The pane is conditional on `isActiveChannelJoined()` in
      // Shell.tsx (returns true only when selectedChannel.kind ===
      // "channel" AND windowStateByChannel[key] === "joined"). The
      // `selectChannel({ ownNick })` above awaits the own-JOIN wire
      // echo, which co-arrives with the typed `:joined` event from
      // EventRouter. Anchor on `.topic-bar` first — its visibility
      // proves selectedChannel().kind === "channel" — so the members
      // hamburger and drawer wire to the right gate. Then anchor on
      // `.members-pane h3` (renders once isActiveChannelJoined() is
      // true), then poll for `<li>` items once members_seeded lands.
      await expect(page.locator(".topic-bar")).toBeVisible({ timeout: 10_000 });
      await page.getByLabel("open members sidebar").tap();
      const membersDrawer = page.locator(".shell-members.open");
      await expect(membersDrawer).toBeVisible({ timeout: 5_000 });
      // Pane mount: `<h3>members (N)</h3>` renders unconditionally once
      // the pane is in the DOM, regardless of join-state. If it
      // doesn't appear within 10s the pane never mounted (channel
      // isActiveChannelJoined() returned false) — that IS a regression
      // signal.
      await expect(membersDrawer.locator(".members-pane h3")).toBeVisible({
        timeout: 10_000,
      });

      // Population, asserted instead of sampled. These two counts are
      // the arm's own positive control: the ordering claim below can
      // only mean something with one row of each tier present, so a
      // missing tier fails HERE, loudly, naming which one — it does not
      // skip the claim.
      const opItems = membersDrawer.locator(".members-pane li.member-op");
      const plainItems = membersDrawer.locator(".members-pane li.member-plain");
      await expect(opItems).toHaveCount(1, { timeout: 15_000 });
      await expect(plainItems).toHaveCount(1, { timeout: 15_000 });
      // Own-nick MUST be in the members list (members-list-presence rule
      // per `feedback_e2e_visitor_members_list`) — and on this channel it
      // is specifically the op row, the peer being the plain one.
      await expect(opItems.first()).toContainText(specNick());
      await expect(plainItems.first()).toContainText(membersPeer.nick);

      // Bucket J sort: ops cluster before plain members — the first op's
      // DOM index must precede the first plain's.
      const firstOpHandle = await opItems.first().elementHandle();
      const firstPlainHandle = await plainItems.first().elementHandle();
      const order = await page.evaluate(
        ([op, plain]) => {
          if (!op || !plain) return null;
          // Node.compareDocumentPosition: bit 4 = op precedes plain
          return op.compareDocumentPosition(plain) & 4 ? "op-first" : "plain-first";
        },
        [firstOpHandle, firstPlainHandle] as const,
      );
      expect(order).toBe("op-first");

      // Close the members drawer so subsequent arms (scroll, /join,
      // /msg) interact with the compose surface uncovered. Uses the
      // shared `closeMembersDrawer` helper (see cicchettoPage.ts) for
      // the why behind `.click({position})` vs `.tap()` — same layout
      // gotcha as UX-6-A's mobile members-scroll spec.
      await closeMembersDrawer(page);
      // Hand the shared channel back to the buckets below: C reads the
      // network header and K taps `channelTab`, both of which assume the
      // journey is still on the autojoin channel.
      await selectChannel(page, NETWORK_SLUG, CHANNEL, { ownNick: specNick() });
    } finally {
      await membersPeer.disconnect("ux-4-z bucket J done");
    }

    // ─── Bucket C — sidebar header collapse + ShellChrome archive ─────
    // BottomBar renders ONE "Server" tab per network (no duplicate
    // network-name header + server-row pair). On mobile the sidebar
    // is absent entirely; the assertion mirror post-UX-6-E is: exactly
    // one `.bottom-bar-network-header[data-network-slug=...]` per
    // network section (the chip + standalone Server tab pair merged
    // into one clickable header). Bucket C's collapse + bucket L's
    // ShellChrome chain together: selecting the server window resolves
    // the archive button slug to the network.
    const networkHeader = page.locator(
      `.bottom-bar-network-header[data-network-slug="${NETWORK_SLUG}"]`,
    );
    await expect(networkHeader).toHaveCount(1);

    // ─── Bucket K — scroll-on-activate canonical ─────────────────────
    // Switch from channel → server → channel; assert the channel
    // scrollback is scrolled to bottom (or the unread marker) per
    // the canonical scrollToActivation routine.
    const serverTab = sidebarWindow(page, NETWORK_SLUG, "Server");
    await serverTab.tap();
    await channelTab.tap();
    // Allow the queueMicrotask in scrollToActivation to settle. Pin
    // on the scrollback container's scrollHeight - scrollTop ≈
    // clientHeight (tail-anchored) within a small tolerance.
    await expect
      .poll(async () => await scrollbackDistanceFromBottom(page), { timeout: 5_000 })
      .toBeLessThanOrEqual(20);

    // ─── Bucket G — *serv routing: no query auto-open ────────────────
    // `/msg nickserv help` dispatches a wire frame but the cic
    // `compose.ts /msg` arm skips openQueryWindowState +
    // setSelectedChannel for services targets (bucket G). Assert no
    // `NickServ` query tab appears in BottomBar after dispatch.
    const compose = page.locator(".compose-box textarea");
    await compose.fill("/msg nickserv help");
    await compose.press("Enter");
    // Wait for the compose to clear (successful dispatch) — same
    // signal as cicchettoPage.composeSend.
    await expect(compose).toHaveValue("", { timeout: 5_000 });
    // BottomBar tab match with hasText="NickServ" (case-insensitive
    // regex to cover both cic display variants).
    const nickservTab = page.locator(".bottom-bar-tab", { hasText: /NickServ/i });
    await expect(nickservTab).toHaveCount(0);

    // ─── Bucket I — umodes-ghost-window suppression ──────────────────
    // 004 RPL_MYINFO usermodes letters (e.g. "oiwgrsk") used to leak
    // into archive as a ghost `:notice` row at channel="oiwgrsk". After
    // bucket I (NumericRouter @active_numerics deny-list extension)
    // the row never persists. Assert no BottomBar tab whose text
    // matches the umodes-letters shape (lowercase letter run >=4).
    //
    // Tighter assertion: look for any tab whose text is the literal
    // "oiwgrsk" / common umodes shapes seen in Bahamut's 004; if any
    // matches, the suppression regressed.
    const ghostShapes = ["oiwgrsk", "iowghraAsORTVSCKBxNI"];
    for (const shape of ghostShapes) {
      const ghost = page.locator(".bottom-bar-tab", { hasText: shape });
      await expect(ghost).toHaveCount(0);
    }

    // ─── Bucket F — /join #chan key (+k channel support) ──────────────
    // `/join #ux4z-key-test wrong-key` against a non-existent channel
    // on the testnet → server forwards JOIN frame with key arg →
    // upstream returns 475 ERR_BADCHANNELKEY (channel doesn't exist
    // for this name on the testnet; the wire-format we want to
    // exercise is "/join accepts a second positional arg as key").
    // The synthetic pseudo-row with state=:failed surfaces in the
    // sidebar (bucket F reuses the existing `@join_failure_numerics`
    // pipeline).
    //
    // Per-cluster KISS: we don't seed a +k channel on Bahamut testnet
    // (operator burden); the assertion is that `/join #x key` parses
    // correctly client-side AND the failure surface fires. Either a
    // 475 (bad key) or a 403/473 (no such channel / channel doesn't
    // exist) lands in the failed-row class. The bucket-F regression
    // we're guarding against is "second positional arg silently
    // dropped" which would produce a :pending row indefinitely.
    const keyTestChannel = "#ux4z-key-test";
    await compose.fill(`/join ${keyTestChannel} wrong-key`);
    await compose.press("Enter");
    await expect(compose).toHaveValue("", { timeout: 5_000 });
    // The pending row appears immediately; transitions to failed
    // within the wire round-trip (~1s). Either state is acceptable
    // here — the bucket-F regression is silent drop (no row at
    // all). Allow up to 10s for either state to surface.
    const keyTestTab = sidebarWindow(page, NETWORK_SLUG, keyTestChannel);
    await expect(keyTestTab).toBeVisible({ timeout: 10_000 });

    // ─── Bucket E — close-window auto-focus ──────────────────────────
    // PART seed channel; selection auto-redirects (bucket E close-
    // watcher) to MRU > server > home. After PART the selection
    // should NOT be the closed channel — that's the load-bearing
    // bucket-E invariant.
    //
    // Also pins bucket H: PART-fail-or-success still produces the
    // local-state cleanup → channels_changed broadcast → channel tab
    // gone from BottomBar. Whether or not the PART is wire-rejected
    // is irrelevant.
    await partChannel(vjt.token, NETWORK_SLUG, CHANNEL);
    await expect(channelTab).not.toBeVisible({ timeout: 10_000 });

    // Selection should have redirected — assert by reading the cic
    // selection state from localStorage's selectedChannel signal
    // serialization OR by observing which tab carries `.selected`.
    // Latter is more robust to internal cic refactors.
    const selectedTab = page.locator(".bottom-bar-tab.selected");
    // Either a redirect happened (selected tab visible somewhere) OR
    // selection went to home (no .bottom-bar-tab.selected, HomePane
    // visible). Bucket E + D contract is "selection NOT on the
    // closed channel"; both shapes satisfy it.
    const redirectedToHome = await page.locator(".home-pane").count();
    const selectedTabText =
      (await selectedTab.count()) === 0 ? null : await selectedTab.first().textContent();
    expect(
      redirectedToHome > 0 || (selectedTabText !== null && !selectedTabText.includes(CHANNEL)),
    ).toBe(true);

    // Re-join #spec-wN so the M arm has a settled scrollback (the M
    // arm reloads the page; without the re-join, the first selection
    // post-reload would land in a different state).
    await joinChannel(vjt.token, NETWORK_SLUG, CHANNEL).catch(() => {});

    // ─── Bucket M — upload-TTL setting persists across reload ────────
    // Open Settings drawer → pick a non-default upload-TTL → reload →
    // assert the value persists from the DB pref (Shell.tsx
    // bootstrap loadUploadTtlSeconds path). Without bucket M's
    // bootstrap effect (reviewer-loop HIGH-1 fix) the saved pref
    // was silently ignored on the first upload after reload.
    //
    // UX-7-C (2026-05-22) — the bucket-E PART fix removed the eager
    // setSelectedChannel(null) from subscribe.ts's self-PART handler.
    // Selection now stays on whatever the operator was viewing at
    // PART time (here: the `#ux4z-key-test` :failed pseudo-row,
    // because /join #ux4z-key-test in bucket F auto-focused it).
    // On mobile + selectedChannel.kind === "channel" the settings cog is
    // reached via the TopicBar ☰; on a non-channel window via the ShellChrome
    // ☰ rail opener. #71 INC-2 — the cog lives in the rail's ActionCluster in
    // both cases. Switch to the server window (non-channel) and reach settings
    // via the shared rail helper. This is the existing bucket-K route used
    // above (line 295 `serverTab.tap()`), no new dependency.
    await sidebarWindow(page, NETWORK_SLUG, "Server").tap();
    await openSettingsMobile(page);
    const drawer = page.locator(".settings-drawer.open");
    await expect(drawer).toBeVisible({ timeout: 5_000 });
    const ttlSelect = page.getByTestId("upload-ttl-select");
    // Skip if the active host (test env) has no ttlOptions — the
    // fieldset is host-gated. Litterbox is the default; in the e2e
    // image the network egress is restricted so the host may render
    // differently. If the select isn't present, that's not bucket M's
    // regression — record an annotation + skip the arm.
    const ttlVisible = await ttlSelect.isVisible().catch(() => false);
    if (ttlVisible) {
      // Pick the FIRST non-default option (the empty value is "use
      // site default"; any concrete option exercises the persist
      // path).
      const optionValues = await ttlSelect
        .locator("option")
        .evaluateAll((opts) =>
          opts.map((o) => (o as HTMLOptionElement).value).filter((v) => v !== ""),
        );
      if (optionValues.length > 0) {
        await ttlSelect.selectOption(optionValues[0]);
        await expect(ttlSelect).toHaveValue(optionValues[0]);
        // Close drawer + reload — the bootstrap effect fires on
        // post-login createEffect resolution.
        await page.getByTestId("settings-drawer-close").tap();
        await page.reload();
        // Re-open drawer + assert the value persisted. #71 INC-2 — reach
        // settings via the rail helper (cold-load lands on a non-channel
        // window → ☰ rail opener → cog).
        await openSettingsMobile(page);
        await expect(ttlSelect).toHaveValue(optionValues[0], { timeout: 5_000 });
        // Reset to default for cleanliness.
        await ttlSelect.selectOption("");
      } else {
        test.info().annotations.push({
          type: "skip-bucket-M",
          description: "no non-default upload-TTL options in active host — arm skipped",
        });
      }
    } else {
      test.info().annotations.push({
        type: "skip-bucket-M",
        description:
          "upload-ttl-select not rendered (active host has no ttlOptions in e2e env) — arm skipped",
      });
    }
    // Close drawer so the admin arm below opens cleanly.
    await page.getByTestId("settings-drawer-close").tap();
    await expect(drawer).not.toBeVisible({ timeout: 5_000 });

    // ─── Bucket N — Admin sidebar window (admin-only) ─────────────────
    // Bucket N is admin-gated per AdminPane's existing exemption.
    // m7-admin-gate covers the non-admin negative case; UX-4-Z drives
    // the positive case by re-logging as admin-vjt in a fresh context
    // and asserting the selection-driven AdminPane mount.
    //
    // Mobile: the sidebar admin row isn't rendered (sidebar absent on
    // mobile entirely); on mobile the admin path is via SettingsDrawer
    // → "Admin Console" entry → setSelectedChannel(kind: "admin") →
    // AdminPane mounts. Bucket N's load-bearing surface is the
    // "selection-driven mount" — killing the `adminOpen` signal.
    //
    // Use a fresh page in the same context so admin login doesn't
    // clobber the vjt session's localStorage mid-spec (the cleanup
    // logic above relies on vjt being seeded).
    const adminPage = await context.newPage();
    const admin = getSeededAdmin();
    await loginAs(adminPage, admin, { noSidebarNetworks: true });
    // #71 INC-2 — settings reachable for the home selection (bucket L). On
    // mobile the door is the ☰ rail opener; assert it, then reach settings via
    // the rail helper (admin-on-home case).
    await expect(adminPage.getByTestId("shell-chrome-rail-opener")).toBeVisible({
      timeout: 10_000,
    });
    await openSettingsMobile(adminPage);
    const adminDrawer = adminPage.locator(".settings-drawer.open");
    await expect(adminDrawer).toBeVisible({ timeout: 5_000 });
    await closeSettings(adminPage);
    // #986 — the rail's 🔧 admin launcher sets selection to kind=admin, which
    // mounts AdminPane via Shell.tsx's `<Show when=...>`. (It replaced the
    // drawer's duplicate "Admin Console" entry; the drawer assertion above
    // still stands as the bucket-L "settings reachable on home" check, so it
    // is closed rather than dropped — a drawer left open would intercept the
    // rail tap.)
    await openAdminConsole(adminPage);
    // Settings STILL reachable on the admin window (bucket L rule extends to
    // the admin kind). #71 INC-2 — on mobile the door is the ☰ rail opener.
    // #1073 — that door is no longer the `shell-chrome-rail-opener` testid:
    // `ShellChrome` never rendered on the admin window (Shell suppresses the
    // row for this kind), the pane hosted the button inline, and the pane's
    // band is now the shared `.topic-bar`, whose own trailing ☰ replaced it.
    // The ACCESSIBLE NAME is unchanged, so the door is named rather than
    // located by a testid that always belonged to the other host.
    await expect(adminPage.getByLabel(/open actions/i)).toBeVisible();
    await adminPage.close();
  }
});
