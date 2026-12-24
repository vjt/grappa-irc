// Issue 362 — the pseudo-language in the operator console: every tab, the page
// of a user, the page of the ended sessions, and each button that asks again.
// The debug tab stays English (biome.json says why).
//
// The console is fed from here: every request under /admin/ is answered in the
// page, and the admin topic carries only our events. The names are digits, so a
// letter on the screen is either a code of the server, which stays the same in
// every language and is listed by each scene, or a text that is not translated.
// A verb without an answer fails, which is how its error gets on the screen.
//
// Not reached: the messages while a tab loads, and a port or a position that is
// not a number, which the browser refuses before the page sees it.
//
// Titles with `@webkit` run on the iPhone project, the others on chromium.

import { expect, type Page, test } from "@playwright/test";
import type {
  AccountsAdminWireT,
  AdminEventsWireEvent,
  AdminEventsWireEventKind,
  AdminOverviewWireT,
  AdmissionNetworkCircuitAdminWireT,
  LiveIntrospectionAdminWireT,
  NetworksAdminWireT,
  NetworksCredentialsAdminWireT,
  NetworksFeaturedChannelsAdminWireT,
  NetworksServersAdminWireT,
  ServerSettingsWireAdminAutoAwayView,
  ServerSettingsWireUploadView,
  SessionLogWireT,
  VhostsAdminWireGrantJson,
  VhostsAdminWireVhostJson,
  VisitorsAdminWireT,
} from "../../src/lib/wireTypes";
import { adminLogin, openAdminConsole, openRailMenu } from "../fixtures/cicchettoPage";
import { answerFetchInPage, type FetchAnswer } from "../fixtures/fetchInPage";
import { expectPseudoUnder, speakPseudo } from "../fixtures/pseudo";
import { getSeededAdmin } from "../fixtures/seedData";

const ADMIN_TOPIC = "grappa:admin:events";
const PANE = ".admin-pane";
const MIB = 1024 * 1024;
const AT = "2026-01-01T00:00:00Z";
const stamps = { inserted_at: AT, updated_at: AT };
/** An id of a subject, which has no letters. */
const id = (n: number) => `00000000-0000-4000-8000-${`${n}`.padStart(12, "0")}`;

const json = (status: number, body: unknown): FetchAnswer => ({
  status,
  headers: { "content-type": "application/json" },
  body: JSON.stringify(body),
});
/** What the server answers, by method and path. The rest is an error 500, "code". */
type Answers = Record<string, FetchAnswer>;

type Console = {
  /** Changes what the server answers from now on. */
  answers: Answers;
  /** Sends `payload` on the admin topic, as the server does. */
  push: (event: string, payload: object) => void;
};

/** While the drawer slides out the page can be scrolled sideways: everything on it reads as cut. */
const drawerAtRest = (page: Page) =>
  expect
    .poll(() =>
      page.evaluate(
        () =>
          document.querySelector(".shell-members")?.getAnimations().length === 0 ||
          innerWidth >= 900,
      ),
    )
    .toBe(true);

async function openConsole(page: Page, answers: Answers): Promise<Console> {
  await answerFetchInPage(page, { url: /\/admin\//, method: null }, ({ url, method }) => {
    const path = new URL(url).pathname;
    return answers[`${method} ${path}`] ?? json(500, { error: "code" });
  });
  let push: Console["push"] = () => {
    throw new Error("the page has not joined the admin topic");
  };
  let joined = false;
  await page.routeWebSocket(/\/socket\/websocket/, (socket) => {
    const server = socket.connectToServer();
    socket.onMessage((message) => {
      const [joinRef, , topic, event] = JSON.parse(`${message}`);
      if (topic === ADMIN_TOPIC && event === "phx_join") {
        joined = true;
        push = (name, payload) =>
          socket.send(JSON.stringify([joinRef, null, topic, name, payload]));
      }
      server.send(message);
    });
    // The real events of the other specs would mix with ours.
    server.onMessage((message) => {
      if (typeof message === "string") {
        const [, , topic, event] = JSON.parse(message);
        if (topic === ADMIN_TOPIC && event !== "phx_reply") return;
      }
      socket.send(message);
    });
  });
  await speakPseudo(page);
  await adminLogin(page, getSeededAdmin());
  // The account has no language, so the page says that it changed elsewhere.
  const banner = page.locator('.error-banner[data-source="language-changed"]');
  await banner.locator(".error-banner-dismiss").click();
  await expect(banner).toHaveCount(0);
  await openAdminConsole(page);
  await drawerAtRest(page);
  await expect.poll(() => joined).toBe(true);
  return { answers, push: (event, payload) => push(event, payload) };
}

const expectConsole = (page: Page, values: string[]) =>
  expectPseudoUnder(page, PANE, { names: ".admin-overview-stat-host", values });

const isNarrow = (page: Page) => (page.viewportSize()?.width ?? 0) < 900;

/** The refresh of the open tab: in the card on a desktop, in the rail on a phone. */
async function refresh(page: Page, tab: string): Promise<void> {
  if (isNarrow(page)) await openRailMenu(page);
  await page.getByTestId(`admin-${tab}-refresh`).click();
  await drawerAtRest(page);
}

const openTab = (page: Page, tab: string) => page.getByTestId(`admin-tab-${tab}`).click();

/** The first press of a button that asks again, and then what it asks. */
async function arm(page: Page, testId: string, values: string[]): Promise<void> {
  const button = page.getByTestId(testId);
  await button.click();
  await expect(button).toHaveClass(/confirming/);
  await expect(button).toBeEnabled();
  await expectConsole(page, values);
}

/** The second press, on a verb that has no answer: its error. */
async function confirmFails(page: Page, testId: string, error: string, values: string[]) {
  const before = await page.getByTestId(error).allInnerTexts();
  await page.getByTestId(testId).click();
  await expect.poll(() => page.getByTestId(error).allInnerTexts()).not.toEqual(before);
  await expect(page.getByTestId(error)).toBeVisible();
  await expectConsole(page, values);
}

type Network = NetworksAdminWireT & {
  circuit_state: AdmissionNetworkCircuitAdminWireT | null;
  live_counts: { visitors: number; users: number };
};
const network = (n: number, over: Partial<Network>): Network => ({
  id: n,
  slug: `${n}${n}${n}${n}`,
  services_flavor: null,
  visitor_enabled: true,
  visitor_autoconnect: false,
  max_concurrent_visitor_sessions: 10,
  max_concurrent_user_sessions: null,
  max_per_ip: 2,
  circuit_state: null,
  live_counts: { visitors: 1, users: 2 },
  ...stamps,
  ...over,
});
const circuit = (state: "open" | "closed"): AdmissionNetworkCircuitAdminWireT => ({
  state,
  failure_count: 5,
  window_start_ms: 0,
  cooled_at_ms: 0,
  retry_after_seconds: 90,
});
const NETWORKS = [
  network(1, { circuit_state: circuit("open") }),
  network(2, { circuit_state: circuit("closed"), visitor_enabled: false }),
  network(3, {}),
];
const networks = json(200, { networks: NETWORKS });

const live = {
  nick: "11",
  alive: true,
  pid_inspect: "0",
  mailbox_len: 0,
  memory_bytes: 50_000,
  joined_channels: ["#1", "#2"],
  introspection_degraded: [],
};
const credential = (
  user: number,
  net: number,
  over: Partial<NetworksCredentialsAdminWireT>,
): NetworksCredentialsAdminWireT => ({
  user_id: id(user),
  user_name: "1234",
  network_id: net,
  network_slug: `${net}${net}${net}${net}`,
  nick: "56789",
  ident: null,
  realname: null,
  sasl_user: null,
  auth_method: "none",
  auth_command_template: null,
  autojoin_channels: [],
  last_joined_channels: [],
  connection_state: "connected",
  connection_state_reason: null,
  connection_state_changed_at: null,
  detached_at: null,
  last_seen_at: AT,
  session_ip: "192.0.2.1",
  live_state: live,
  ...stamps,
  ...over,
});
const logEntry = (
  n: number,
  event: SessionLogWireT["event"],
  over: Partial<SessionLogWireT>,
): SessionLogWireT => ({
  id: n,
  session_id: `user:${id(n)}:1`,
  event,
  subject_kind: "user",
  network_id: 1,
  network_slug: "1111",
  nick: "56789",
  old_nick: null,
  reason: null,
  clean: null,
  duration_ms: null,
  delay_ms: null,
  attempt: null,
  at: AT,
  ...over,
});

const KINDS = ["user", "visitor"];

/** Two days from now. */
const LATER = new Date(Date.now() + 2 * 86_400_000).toISOString();

function sessionAnswers(): Answers {
  const visitor = (n: number, over: Partial<VisitorsAdminWireT>): VisitorsAdminWireT => ({
    id: id(n),
    expires_at: null,
    identified: false,
    ip: null,
    session_ip: null,
    inserted_at: AT,
    last_seen_at: null,
    networks: [
      {
        network_slug: "1111",
        network_id: 1,
        nick: `${n}${n}${n}`,
        connection_state: "parked",
        live_state: null,
      },
    ],
    ...over,
  });
  const upstream = { peer_address: "192.0.2.2", peer_port: 6697, peer_name: "192.0.2.3" };
  const session = (user: number, net: number, alive: boolean): LiveIntrospectionAdminWireT => ({
    subject_kind: "user",
    subject_id: id(user),
    subject_label: null,
    last_seen_at: null,
    network_id: net,
    live_state: {
      ...live,
      ...upstream,
      alive,
      introspection_degraded: ["joined_channels", "peer_address"],
    },
  });
  return {
    "GET /admin/networks": networks,
    "GET /admin/visitors": json(200, {
      visitors: [
        visitor(11, { identified: true }),
        visitor(12, {}),
        visitor(13, { expires_at: AT }),
        // Seen "now": the clock of the server is ahead.
        visitor(14, { expires_at: LATER, last_seen_at: LATER }),
      ],
    }),
    "GET /admin/credentials": json(200, { credentials: [credential(1, 1, {})] }),
    // The second and the third have no row in the DB, and a network nobody knows.
    "GET /admin/sessions": json(200, {
      sessions: [session(1, 1, true), session(2, 9, false)],
    }),
    "GET /admin/session_log/sessions": json(200, {
      session_log_sessions: [
        logEntry(11, "disconnected", {
          session_id: `visitor:${id(11)}:1`,
          subject_kind: "visitor",
          clean: true,
          duration_ms: 3_600_000,
        }),
        logEntry(12, "disconnected", {
          session_id: `visitor:${id(12)}:1`,
          subject_kind: "visitor",
          reason: "1",
          clean: false,
        }),
        logEntry(21, "disconnected", { clean: true, duration_ms: 3_600_000 }),
        logEntry(22, "disconnected", { clean: false, reason: "1", nick: null }),
        logEntry(23, "disconnected", {}),
        logEntry(24, "backoff", {
          session_id: `user:${id(24)}:9`,
          network_id: 9,
          network_slug: null,
        }),
      ],
    }),
  };
}

const actor = { actor_user_id: id(1), actor_user_name: "1234" };
const user = { user_id: id(2), user_name: "5678" };
const net = { network_id: 1, network_slug: "1111" };
const server = { ...net, server_id: 1, host: "192.0.2.1", port: 6697 };
const visitorOf = { visitor_id: id(3), visitor_nick: "333" };
const subject = { subject_kind: "user", subject_id: id(2) } as const;
const caps = { max_concurrent_visitor_sessions: 10, max_concurrent_user_sessions: null };

/** `cap_counts_changed` makes no line: it moves the numbers of the networks. */
type LineKind = Exclude<AdminEventsWireEventKind, "cap_counts_changed">;
type EventOf<K> = Omit<Extract<AdminEventsWireEvent, { kind: K }>, "kind" | "at">;
const EVENTS: { [K in LineKind]: EventOf<K>[] } = {
  circuit_open: [{ ...net, threshold: 5, cooldown_ms: 90_000 }],
  circuit_close: [{ ...net, reason: "success" }],
  capacity_reject: [
    { ...net, flow: "login_fresh", error: "code", source_ip: null },
    { ...net, network_slug: null, flow: "login_fresh", error: "code", source_ip: "192.0.2.1" },
  ],
  visitor_deleted: [
    { ...visitorOf, ...actor },
    { ...visitorOf, visitor_nick: null, actor_user_id: null, actor_user_name: null },
  ],
  visitor_reaped: [visitorOf],
  visitor_share_token_minted: [{ ...visitorOf, ...actor }],
  user_share_token_minted: [user],
  reaper_swept: [{ count: 1 }, { count: 1_000 }],
  upload_reaped: [{ ...subject, upload_id: "1", slug: "123" }],
  uploads_swept: [{ count: 1 }, { count: 1_000 }],
  session_disconnected: [{ ...subject, ...net, ...actor }],
  session_terminated: [{ ...subject, ...net, ...actor }],
  network_caps_updated: [{ ...net, ...caps, max_per_ip: 2, ...actor }],
  circuit_reset: [{ ...net, ...actor }],
  user_created: [
    { ...user, ...actor, is_admin: true },
    { ...user, ...actor, is_admin: false },
  ],
  user_updated: [{ ...user, ...actor, is_admin: true }],
  user_password_changed: [{ ...user, ...actor }],
  user_deleted: [{ ...user, ...actor }],
  network_created: [{ ...net, ...actor }],
  network_deleted: [{ ...net, ...actor }],
  server_added: [{ ...server, tls: true, ...actor }],
  server_updated: [{ ...server, tls: true, ...actor }],
  server_removed: [{ ...server, ...actor }],
  credential_bound: [{ ...user, ...net, nick: "56789", ...actor }],
  credential_updated: [{ ...user, ...net, session_action: "spawned", ...actor }],
  credential_unbound: [{ ...user, ...net, ...actor }],
  login_throttled: [
    { source_ip: null, failures: 5, window_ms: 60_000 },
    {
      source_ip: "192.0.2.1",
      failures: 5,
      window_ms: 3_600_000,
      door: "visitor_login",
      scope: "ip",
    },
    {
      source_ip: "192.0.2.1",
      failures: 5,
      window_ms: 90_000,
      door: "visitor_login",
      scope: "ip_account",
    },
  ],
  web_session_severed: [{ ...subject, failures: 5, window_ms: 60_000 }],
};
const EVENT_CODES = ["success", "login_fresh", "code", "net#", "+tls", "true", "spawned"];

const OVERVIEW: AdminOverviewWireT = {
  sessions: 3,
  visitors: { total: 5, live: 2 },
  hostname: "192.0.2.1",
  loadavg: 0.5,
  version: "1.2.3",
};
const VERSION = "v1.2.3";

for (const { tag, width } of [
  { tag: "", width: 1280 },
  { tag: "", width: 393 },
  { tag: "", width: 320 },
  { tag: "@webkit ", width: 393 },
  { tag: "@webkit ", width: 320 },
]) {
  test.describe(`${tag}issue 362 — the pseudo-language in the console, ${width} px`, () => {
    test.use({ viewport: { width, height: 660 }, hasTouch: width < 1000 });
    test.setTimeout(120_000);
    const narrow = width < 900;

    test("the sessions: the numbers at the top, every row, every question", async ({ page }) => {
      const { push } = await openConsole(page, sessionAnswers());
      const codes = [...KINDS, VERSION, AT, LATER, "connected", "parked", "joined_channels"];
      codes.push("peer_address", "disconnected", "code");
      push("overview", OVERVIEW);
      await expect(page.getByTestId("admin-overview-stats")).toBeVisible();
      const rows = page.locator(".admin-sessions-row");
      await expect(rows).toHaveCount(6);
      await expectConsole(page, codes);
      push("overview", { ...OVERVIEW, loadavg: null });
      await expect(page.getByTestId("admin-overview-loadavg")).toContainText("—");
      await page.getByTestId("admin-sessions-sort-last_seen").click();
      await page.getByTestId("admin-sessions-sort-last_seen").click();
      await expectConsole(page, codes);

      const error = "admin-sessions-error";
      const userKey = `user:${id(1)}:1`;
      for (const verb of ["disconnect", "terminate"]) {
        if (narrow) {
          await page.getByTestId(`admin-session-actions-menu-${userKey}`).click();
          const menu = page.locator(".context-menu");
          await expect(menu).toBeVisible();
          await expectPseudoUnder(page, ".context-menu", { names: ".none", values: codes });
          await menu
            .locator(".context-menu-item")
            .nth(verb === "disconnect" ? 0 : 1)
            .click();
          await expect(page.getByTestId(`admin-session-${verb}-${userKey}`)).toHaveClass(
            /confirming/,
          );
          await expectConsole(page, codes);
        } else await arm(page, `admin-session-${verb}-${userKey}`, codes);
        await confirmFails(page, `admin-session-${verb}-${userKey}`, error, codes);
      }
      const visitorKey = `visitor:${id(11)}:1`;
      await arm(page, `admin-session-reconnect-${visitorKey}`, codes);
      await confirmFails(page, `admin-session-reconnect-${visitorKey}`, error, codes);

      for (const n of [11, 12, 13, 14]) {
        await page.getByTestId(`admin-session-details-visitor:${id(n)}:1`).click();
        await expect(page.getByTestId(`admin-session-detail-visitor:${id(n)}:1`)).toBeVisible();
        await expectConsole(page, codes);
      }
      await arm(page, `admin-session-delete-visitor:${id(14)}:1`, codes);
      await confirmFails(page, `admin-session-delete-visitor:${id(14)}:1`, error, codes);
      for (const key of [userKey, `user:${id(2)}:9`]) {
        await page.getByTestId(`admin-session-details-${key}`).click();
        await expect(page.getByTestId(`admin-session-detail-${key}`)).toBeVisible();
        await expectConsole(page, codes);
      }
    });

    test("the ended sessions, and the two lists without a row", async ({ page }) => {
      const answers = sessionAnswers();
      const { push } = await openConsole(page, answers);
      push("overview", OVERVIEW);
      await page.getByTestId("admin-sessions-ended-open").click();
      await expect(page.locator(".admin-ended-session-row")).toHaveCount(4);
      const codes = [...KINDS, VERSION, "disconnected", "backoff"];
      await expectConsole(page, codes);
      await page.getByTestId("admin-ended-sessions-back").click();
      Object.assign(answers, {
        "GET /admin/visitors": json(200, { visitors: [] }),
        "GET /admin/credentials": json(200, { credentials: [] }),
        "GET /admin/sessions": json(200, { sessions: [] }),
        "GET /admin/session_log/sessions": json(200, { session_log_sessions: [] }),
      });
      await refresh(page, "sessions");
      await expect(page.getByTestId("admin-sessions-empty")).toBeVisible();
      await expectConsole(page, codes);
      await page.getByTestId("admin-sessions-ended-open").click();
      await expect(page.getByTestId("admin-ended-sessions-empty")).toBeVisible();
      await expectConsole(page, codes);
    });

    test("the events, every kind of them, and the session log", async ({ page }) => {
      const answers: Answers = {
        ...sessionAnswers(),
        "GET /admin/session_log": json(200, { session_log: [] }),
      };
      const { push } = await openConsole(page, answers);
      await openTab(page, "events");
      await expect(page.locator("#admin-tab-events .adm-empty")).toBeVisible();
      await expectConsole(page, []);
      const lines = Object.entries(EVENTS).flatMap(([kind, events]) =>
        events.map((event) => ({ kind, at: AT, ...event })),
      );
      for (const line of lines) push("event", line);
      await expect(page.locator("#admin-tab-events .adm-log-row")).toHaveCount(lines.length);
      await expectConsole(page, [
        ...KINDS,
        ...Object.keys(EVENTS),
        ...EVENT_CODES,
        "visitor_login",
      ]);

      await openTab(page, "session_log");
      await expect(page.getByTestId("admin-session-log-empty")).toBeVisible();
      await expectConsole(page, []);
      const disconnected = { reason: "1", clean: false, duration_ms: 90_000 };
      const entries = [
        logEntry(1, "connected", { nick: null, network_slug: null }),
        logEntry(2, "registered", {}),
        logEntry(3, "identified", {}),
        logEntry(4, "deidentified", {}),
        logEntry(5, "disconnected", { clean: true }),
        logEntry(6, "disconnected", disconnected),
        logEntry(7, "backoff", {}),
        logEntry(8, "backoff", { attempt: 2 }),
        logEntry(9, "backoff", { delay_ms: 5_000 }),
        logEntry(10, "backoff", { delay_ms: 5_000, attempt: 2 }),
        logEntry(11, "nick_changed", { old_nick: "1234" }),
      ];
      answers["GET /admin/session_log"] = json(200, { session_log: entries });
      await refresh(page, "session-log");
      await expect(page.locator("#admin-tab-session_log .adm-log-row")).toHaveCount(entries.length);
      await expectConsole(page, [...KINDS, "NickServ", "net#"]);
    });

    test("the networks, their servers and their featured channels", async ({ page }) => {
      const serverRow = (n: number, on: boolean): NetworksServersAdminWireT => ({
        id: n,
        network_id: 1,
        host: "192.0.2.1",
        port: 6697,
        tls: on,
        tls_verify: true,
        priority: 0,
        enabled: on,
        source_address: null,
        ...stamps,
      });
      const featured = (n: number, on: boolean): NetworksFeaturedChannelsAdminWireT => ({
        id: n,
        network_id: 1,
        name: `#${n}`,
        description: "12",
        position: n,
        enabled: on,
        ...stamps,
      });
      const answers: Answers = {
        ...sessionAnswers(),
        "GET /admin/networks/1/servers": json(200, {
          servers: [serverRow(1, true), serverRow(2, false)],
        }),
        "GET /admin/networks/1/featured_channels": json(200, {
          featured_channels: [featured(1, true), featured(2, false)],
        }),
        "GET /admin/networks/3/servers": json(200, { servers: [] }),
        "GET /admin/networks/3/featured_channels": json(200, { featured_channels: [] }),
        "GET /admin/networks/1/message_count": json(200, { message_count: 1 }),
        "GET /admin/networks/3/message_count": json(200, { message_count: 12_345 }),
      };
      await openConsole(page, answers);
      await openTab(page, "networks");
      const error = "admin-networks-error";
      const codes = [
        "POST /admin/networks",
        "azzurra",
        "atheme",
        "oftc",
        "unknown",
        "closed",
        "code",
      ];
      await expect(page.locator(".admin-networks-row")).toHaveCount(3);
      await expectConsole(page, codes);

      const sweep = "admin-networks-force-reap";
      await arm(page, sweep, codes);
      await confirmFails(page, sweep, error, codes);
      const swept = { swept_count: 1, swept_at: AT };
      answers["POST /admin/reaper/run"] = json(200, swept);
      await page.getByTestId(sweep).click();
      await page.getByTestId(sweep).click();
      await expect(page.getByTestId("admin-networks-reap-result")).toBeVisible();
      await page.getByTestId("admin-networks-create-slug").fill("12");
      await confirmFails(page, "admin-networks-create-submit", error, codes);

      await arm(page, "admin-network-reset-circuit-1111", codes);
      await confirmFails(page, "admin-network-reset-circuit-1111", error, codes);
      await arm(page, "admin-network-delete-1111", codes);
      answers["DELETE /admin/networks/1"] = json(409, {
        error: "credentials_present",
        credential_count: 2,
      });
      await confirmFails(page, "admin-network-delete-1111", error, codes);
      await arm(page, "admin-network-delete-3333", codes);
      await confirmFails(page, "admin-network-delete-3333", error, codes);
      // Network 2 has no answer for its count, its servers and its channels.
      await page.getByTestId("admin-network-delete-2222").click();
      await expect(page.getByTestId(error)).toContainText("2222");
      await expectConsole(page, codes);
      await page.getByTestId("admin-network-expand-2222").click();
      await expect(page.getByTestId("admin-network-servers-2222")).toBeVisible();
      await expectConsole(page, codes);
      await page.getByTestId("admin-network-expand-3333").click();
      await expect(page.getByTestId("admin-network-featured-empty-3333")).toBeVisible();
      await expectConsole(page, codes);

      await page.getByTestId("admin-network-expand-1111").click();
      await expect(page.getByTestId("admin-network-featured-table-1111")).toBeVisible();
      await expectConsole(page, codes);
      await page.getByTestId("admin-network-max-per-ip-1111").fill("");
      await confirmFails(page, "admin-network-save-1111", error, codes);
      await page.getByTestId("admin-network-add-server-host-1111").fill("192.0.2.9");
      await confirmFails(page, "admin-network-add-server-submit-1111", error, codes);
      await confirmFails(page, "admin-network-server-toggle-tls-1111-1", error, codes);
      await page.getByTestId("admin-network-server-source-input-1111-1").fill("192.0.2.8");
      await confirmFails(page, "admin-network-server-source-save-1111-1", error, codes);
      await arm(page, "admin-network-server-delete-1111-1", codes);
      await confirmFails(page, "admin-network-server-delete-1111-1", error, codes);
      await page.getByTestId("admin-network-add-featured-name-1111").fill("#9");
      await confirmFails(page, "admin-network-add-featured-submit-1111", error, codes);
      await confirmFails(page, "admin-network-featured-toggle-1111-1", error, codes);
      await arm(page, "admin-network-featured-delete-1111-1", codes);
      await confirmFails(page, "admin-network-featured-delete-1111-1", error, codes);
    });

    test("the vhosts and the uploads", async ({ page }) => {
      const vhost = (n: number, inPool: boolean): VhostsAdminWireVhostJson => ({
        id: n,
        address: `192.0.2.${n}`,
        in_pool: inPool,
        generally_available: false,
        ...stamps,
      });
      const grant: VhostsAdminWireGrantJson = {
        id: 1,
        vhost_id: 1,
        subject_type: "visitor",
        subject_id: id(3),
        subject_label: "333",
      };
      const list = { vhosts: [vhost(1, true), vhost(2, false)], grants: [grant] };
      const answers: Answers = {
        ...sessionAnswers(),
        "GET /admin/vhosts": json(200, { ...list, host_candidates: ["192.0.2.9"] }),
      };
      await openConsole(page, answers);
      await openTab(page, "vhosts");
      const codes = [...KINDS, "code"];
      const error = "admin-vhosts-error";
      await expect(page.locator(".admin-vhosts-row")).toHaveCount(2);
      await expectConsole(page, codes);
      await page.getByTestId("vhost-create-in-pool").check();
      await confirmFails(page, "vhost-create-submit", error, codes);
      await confirmFails(page, "vhost-in-pool-toggle-2", error, codes);
      await arm(page, "admin-vhost-delete-1", codes);
      await confirmFails(page, "admin-vhost-delete-1", error, codes);
      await arm(page, "admin-vhost-grant-revoke-1", codes);
      await confirmFails(page, "admin-vhost-grant-revoke-1", error, codes);
      answers["GET /admin/vhosts"] = json(200, { vhosts: [], grants: [], host_candidates: [] });
      await page.getByTestId("admin-tab-uploads").click();
      await page.getByTestId("admin-tab-vhosts").click();
      await expect(page.getByTestId("admin-vhosts-empty")).toBeVisible();
      await expectConsole(page, codes);

      const upload = {
        id: "1",
        slug: "1234567890",
        mime: "1/2",
        bytes: 123_456,
        original_filename: "12345.678",
        subject_kind: "user",
        subject_id: id(2),
        expires_at: AT,
        deleted_at: null as string | null,
        inserted_at: AT,
      };
      const gone = {
        ...upload,
        id: "2",
        original_filename: null,
        expires_at: null,
        deleted_at: AT,
      };
      const budget = { live_bytes_sum: 5 * MIB, global_cap_bytes: 10 * MIB };
      answers["GET /admin/uploads"] = json(200, { uploads: [upload, gone], ...budget });
      await openTab(page, "uploads");
      await expect(page.locator(".admin-uploads-row")).toHaveCount(2);
      await expectConsole(page, codes);
      await arm(page, "admin-upload-delete-1", codes);
      await confirmFails(page, "admin-upload-delete-1", "admin-uploads-error", codes);
      answers["GET /admin/uploads"] = json(200, { uploads: [], ...budget, global_cap_bytes: 0 });
      await openTab(page, "vhosts");
      await openTab(page, "uploads");
      await expect(page.getByTestId("admin-uploads-empty")).toBeVisible();
      await expectConsole(page, codes);
    });

    test("the users, and the page of one", async ({ page }) => {
      const account = (n: number, isAdmin: boolean): AccountsAdminWireT => ({
        id: id(n),
        name: `${n}${n}${n}${n}`,
        is_admin: isAdmin,
        live_session_count: 1,
        ...stamps,
      });
      const mine = [
        credential(1, 1, { auth_method: "nickserv_identify" }),
        credential(1, 2, { connection_state: "failing", live_state: null }),
      ];
      const answers: Answers = {
        ...sessionAnswers(),
        "GET /admin/users": json(200, { users: [account(1, true), account(2, false)] }),
        "GET /admin/credentials": json(200, { credentials: mine }),
      };
      await openConsole(page, answers);
      await openTab(page, "users");
      const error = "admin-users-error";
      // The address of the verb is under the title of two cards.
      const codes = ["code", "POST /admin/users", "PUT /admin/users/:id/password"];
      await expect(page.locator(".admin-users-row")).toHaveCount(2);
      await expectConsole(page, codes);
      if (narrow) {
        await page.getByTestId(`admin-user-details-${id(1)}`).click();
        await expect(page.getByTestId(`admin-user-detail-${id(1)}`)).toBeVisible();
      }
      await page.getByTestId("admin-users-create-name").fill("12");
      await page.getByTestId("admin-users-create-password").fill("12");
      await confirmFails(page, "admin-users-create-submit", error, codes);
      await confirmFails(page, `admin-user-toggle-admin-${id(1)}`, error, codes);
      await page.getByTestId(`admin-user-rotate-password-${id(1)}`).click();
      await page.getByTestId(`admin-user-rotate-input-${id(1)}`).fill("12");
      await confirmFails(page, `admin-user-rotate-submit-${id(1)}`, error, codes);
      await arm(page, `admin-user-delete-${id(2)}`, codes);
      await confirmFails(page, `admin-user-delete-${id(2)}`, error, codes);

      await page.getByTestId(`admin-user-networks-${id(1)}`).click();
      const states = ["connected", "failing", "sasl", "server_pass", "none", "nickserv_identify"];
      const all = [...codes, ...states, "stopped", "start_failed"];
      const pageError = "admin-user-page-error";
      await expect(page.locator(".admin-user-network")).toHaveCount(3);
      await expectConsole(page, all);
      await page.getByTestId("admin-user-network-enabled-3").check();
      await expect(page.getByTestId("admin-user-network-form-3")).toBeVisible();
      await expectConsole(page, all);
      await page.getByTestId("admin-user-network-nick-1").fill("9");
      await confirmFails(page, "admin-user-network-save-1", pageError, all);
      answers[`PATCH /admin/credentials/${id(1)}/1`] = json(200, {
        ...mine[0],
        session_action: "stopped",
        session_error: "start_failed",
      });
      await page.getByTestId("admin-user-network-save-1").click();
      await expect(page.getByTestId("admin-user-network-session-action-1")).toBeVisible();
      await expectConsole(page, all);
      await page.getByTestId("admin-user-network-enabled-1").click();
      await expect(page.getByTestId("admin-user-network-remove-1")).toBeVisible();
      await expectConsole(page, all);
      await confirmFails(page, "admin-user-network-remove-1", pageError, all);
    });

    test("the settings", async ({ page }) => {
      const upload: ServerSettingsWireUploadView = {
        active_host: "embedded",
        image_per_file_cap_bytes: 10 * MIB,
        video_per_file_cap_bytes: 50 * MIB,
        document_per_file_cap_bytes: 10 * MIB,
        audio_per_file_cap_bytes: 25 * MIB,
        global_cap_bytes: 1024 * MIB,
        per_user_cap_bytes: 100 * MIB,
        per_visitor_cap_bytes: 10 * MIB,
        video_max_duration_seconds: 120,
      };
      const autoAway: ServerSettingsWireAdminAutoAwayView = {
        default_debounce_seconds: null,
        fallback_debounce_seconds: 30,
      };
      const dcc = { max_transfer_bytes: 100 * MIB, global_cap_bytes: 1024 * MIB };
      const settings = json(200, { settings: { upload, dcc, auto_away: autoAway } });
      const answers: Answers = { ...sessionAnswers(), "GET /admin/settings": settings };
      await openConsole(page, answers);
      await openTab(page, "settings");
      const save = page.getByTestId("admin-settings-save");
      await expect(save).toBeVisible();
      await expectConsole(page, []);
      await confirmFails(page, "admin-settings-save", "admin-settings-error", ["code"]);
      for (const field of [
        "upload.active_host",
        "upload.image_per_file_cap_bytes",
        "dcc.global_cap_bytes",
        "auto_away.default_debounce_seconds",
      ]) {
        answers["PUT /admin/settings"] = json(422, { error: "invalid_setting", field });
        await save.click();
        await expect(page.locator(".adm-field:has(.admin-settings-field-error)")).toHaveCount(1);
        await expect(page.locator(".adm-field-error")).toBeVisible();
        await expectConsole(page, []);
      }
      answers["PUT /admin/settings"] = settings;
      await save.click();
      await expect(page.getByTestId("admin-settings-saved")).toBeVisible();
      await expectConsole(page, []);
    });

    test("each tab when the server does not answer it", async ({ page }) => {
      await openConsole(page, {});
      for (const { tab, error } of [
        { tab: "sessions", error: "admin-sessions-error" },
        { tab: "session_log", error: "admin-session-log-error" },
        { tab: "networks", error: "admin-networks-error" },
        { tab: "vhosts", error: "admin-vhosts-error" },
        { tab: "users", error: "admin-users-error" },
        { tab: "uploads", error: "admin-uploads-error" },
        { tab: "settings", error: "admin-settings-error" },
      ]) {
        await openTab(page, tab);
        await expect(page.getByTestId(error)).toBeVisible();
        await expectConsole(page, ["code", "POST /admin/users", "POST /admin/networks"]);
      }
    });
  });
}
