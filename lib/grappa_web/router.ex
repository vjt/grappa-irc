defmodule GrappaWeb.Router do
  @moduledoc """
  Top-level router. Pipelines:

    * `:api`     — JSON content negotiation + `X-Grappa-Client-Id`
      extraction (`GrappaWeb.Plugs.ClientId` populates
      `:current_client_id`). Applied to every JSON surface,
      authenticated or not (login is unauthenticated but still JSON,
      and admission gates need the client_id at login time too).
    * `:authn`   — bearer-token authentication. Plugs
      `GrappaWeb.Plugs.Authn`, which assigns `:current_subject` (a
      `{:user, %User{}} | {:visitor, %Visitor{}}` tagged tuple) +
      `:current_session_id` on success and halts with a uniform 401
      JSON body on any failure mode (no header, malformed token,
      unknown / revoked / expired session).
    * `:admin`   — loopback-only gate. Used by `POST /admin/reload`
      and `POST /admin/cic-bundle-changed`; see `Plugs.LoopbackOnly`.
    * `:admin_authn` — operator-console gate (M cluster). Mounted
      downstream of `:authn`; rejects every subject shape except
      `{:user, %User{is_admin: true}}` with a uniform 403. See
      `GrappaWeb.Admin.AuthPlug`.

  Scopes:

    * `/healthz` — outside both pipelines so it answers under any
      condition (load balancers, `curl --fail`, etc.).
    * `/auth/login` — `:api` only. Credentials in, token out.
    * Resource routes (logout, `/me`, networks/channels/messages) —
      `:api` + `:authn`. Resource routes were unprotected through
      Phase 1; gating them here is the load-bearing change of
      Sub-task 2c. The plug halts the conn before the controller
      sees it, so existing controller logic is untouched.
    * `/admin/*` — split across two scopes: the loopback scope
      (`:admin`) for hot-reload + cic-bundle hooks, and the operator
      console scope (`:api + :authn + :admin_authn`) for the M
      cluster's admin surface. Routes don't collide (`/reload` +
      `/cic-bundle-changed` vs `/me` and the rest).

  WebSocket mount (`socket "/socket", GrappaWeb.UserSocket`) lands in
  the Endpoint, not here. Channels do their own auth in
  `UserSocket.connect/3` — this router is HTTP-only.
  """
  use GrappaWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
    plug GrappaWeb.Plugs.ClientId
  end

  pipeline :authn do
    plug GrappaWeb.Plugs.Authn
  end

  # Per-user iso boundary for `/networks/:network_id/...`. Resolves the
  # slug to the integer FK + asserts the authenticated user has a
  # credential for the network. Failures collapse to 404 :not_found
  # (uniform body) so a probing user cannot distinguish "wrong slug"
  # from "someone else's network." See `GrappaWeb.Plugs.ResolveNetwork`
  # moduledoc; this is the CP10 review S14 oracle close.
  pipeline :resolve_network do
    plug GrappaWeb.Plugs.ResolveNetwork
  end

  # Admin pipeline — direct-peer gate. Used by `POST /admin/reload`
  # (CP23 cluster `code-reload` B3). Reachable ONLY from `docker exec
  # grappa curl ...` / `bastille cmd grappa curl ...` inside the box:
  # since #485 every nginx substrate forwards `/admin/*` unfiltered, so
  # this plug is the gate — and it keys on the transport peer, not on the
  # resolved client IP. See `GrappaWeb.Plugs.LoopbackOnly`.
  pipeline :admin do
    plug :accepts, ["json", "text"]
    plug GrappaWeb.Plugs.LoopbackOnly
  end

  # Admin AUTHN pipeline — operator-surface gate. Mounted downstream of
  # `:authn` so `current_subject` is already assigned; rejects every
  # subject shape except `{:user, %User{is_admin: true}}` with a uniform
  # 403. Distinct from `:admin` (loopback-only) because the operator
  # console (M cluster) reaches over the public surface — the
  # `is_admin` bit replaces the loopback gate as the authorization
  # signal. M-cluster M-2.
  pipeline :admin_authn do
    plug GrappaWeb.Admin.AuthPlug
    # GH #1196 — the operator console is the first thing a per-client
    # token must not reach. Mounted inside the admin pipeline rather
    # than repeated per route so a new `/admin` route inherits the scope
    # gate the same way it inherits the `is_admin` gate.
    plug GrappaWeb.Plugs.RequireFullSession
  end

  # GH #1196 — the account's own credential-management surfaces. A
  # per-client token authenticates fine and is refused here with a 403
  # `client_token_scope`: it may read and send as the account, but it may
  # not administer it, re-credential it, or mint another token. Mounted
  # downstream of `:authn`, which assigns `:current_session_kind`.
  pipeline :full_session do
    plug GrappaWeb.Plugs.RequireFullSession
  end

  # GH #630 — coarse per-subject inbound request budget on the REST door.
  # Mounted downstream of `:authn` (reads `current_subject` +
  # `current_session_id`); meters only write methods (the plug self-gates,
  # so GET reads pass through). Over budget → 429; sustained abuse → the
  # web session is severed. The SAME `GrappaWeb.RequestBudget.guard/3` the
  # WS `handle_in` guard calls — one code path, both doors.
  pipeline :request_budget do
    plug GrappaWeb.Plugs.RequestBudget
  end

  # issue 2529 — a multipart body is parsed HERE, by the route that takes
  # it, never by the endpoint (whose `Plug.Parsers` lets it through
  # unread). Both pipelines go after `:authn`, so a body is read only for
  # an authenticated subject, and only up to what the route needs.
  # `:upload_body` is for the three doors whose body a per-file cap polices:
  # its ceiling clears the largest cap an operator can set.
  # `:multipart_body` is for any other route that takes a file.
  # `GrappaWeb.MultipartBodyTest` fails when a route whose action (or a
  # function of its own module) matches `%Plug.Upload{}` pipes through
  # neither, when a route that does not pipes through one, when either comes
  # before `:authn`, and when `:upload_body` reaches any other action.
  pipeline :upload_body do
    plug Plug.Parsers,
      parsers: [{:multipart, length: GrappaWeb.MultipartLimits.upload_length()}],
      pass: ["*/*"]
  end

  pipeline :multipart_body do
    plug Plug.Parsers,
      parsers: [{:multipart, length: GrappaWeb.MultipartLimits.default_length()}],
      pass: ["*/*"]
  end

  scope "/", GrappaWeb do
    pipe_through []

    get "/healthz", HealthController, :show
  end

  scope "/admin", GrappaWeb do
    pipe_through :admin

    post "/reload", AdminController, :reload
    post "/cic-bundle-changed", AdminController, :cic_bundle_changed
  end

  # Operator-console admin surface (M cluster). Distinct from the
  # loopback `/admin/reload` scope above: this stack is `:api + :authn +
  # :admin_authn`, so it's reachable over the public surface AND gated
  # on `current_subject = {:user, %User{is_admin: true}}`. Controllers
  # live under `GrappaWeb.Admin.*` namespace.
  # `:request_budget` belongs here for the same reason it is on every other
  # authenticated scope, and the `is_admin` gate above is not a substitute:
  # it answers WHO may call, never HOW OFTEN. It sits after `:authn`, which
  # is what assigns the `current_subject` + `current_session_id` the budget
  # keys on.
  scope "/admin", GrappaWeb.Admin do
    pipe_through [:api, :authn, :admin_authn, :request_budget]

    get "/me", MeController, :index
    # #1075 — scalar projection for the operator top bar (#1073): session
    # count, visitor total/live, hostname, loadavg, version. Top-level and
    # NOT nested under an existing prefix: the nginx allowlist that made
    # #269 nest under `/admin/sessions/` was deleted with the nginx
    # container in #485 (`infra/snippets/locations-api.conf`), so a new
    # admin path needs no proxy edit. `:admin_authn` is the whole gate.
    get "/overview", OverviewController, :index
    get "/visitors", VisitorsController, :index
    delete "/visitors/:id", VisitorsController, :delete
    # #982 — recovery door for a locked-out visitor. Mints the SAME
    # token `POST /me/share-token` does; `/auth/share/consume` stays the
    # only redeem surface.
    post "/visitors/:id/share-token", VisitorsController, :share_token
    get "/sessions", SessionsController, :index
    post "/sessions/:id/disconnect", SessionsController, :disconnect
    # #269 — Reconnect half of the admin Visitors-tab toggle (visitor-only).
    # Nests under `/admin/sessions/` so it rides the existing nginx
    # allowlist entry — no proxy change.
    post "/sessions/:id/reconnect", SessionsController, :reconnect
    delete "/sessions/:id", SessionsController, :delete

    # #357 — SQLite write-latency / repo query-latency diagnostics. GET
    # returns the cumulative aggregate table (`Grappa.DbLatency.snapshot/0`);
    # POST reset zeroes the counters to open a fresh 25s sample window.
    # Needs its own nginx allowlist alt (`db_latency`).
    get "/db_latency", DbLatencyController, :index
    post "/db_latency/reset", DbLatencyController, :reset

    # M-cluster M-5 (operator console networks pane):
    get "/networks", NetworksController, :index
    patch "/networks/:slug", NetworksController, :update
    # Admin-panel bucket 1 (2026-05-31) — strict-create + delete + server CRUD.
    post "/networks", NetworksController, :create
    delete "/networks/:id", NetworksController, :delete
    # issue 2320 — the delete confirm names the scrollback rows that go.
    get "/networks/:id/message_count", NetworksController, :message_count
    get "/networks/:network_id/servers", ServersController, :index
    post "/networks/:network_id/servers", ServersController, :create
    put "/networks/:network_id/servers/:id", ServersController, :update
    delete "/networks/:network_id/servers/:id", ServersController, :delete
    # #85 — operator-curated featured channels per network. Rides the
    # `networks` admin nginx allowlist alt (no nginx change).
    get "/networks/:network_id/featured_channels", FeaturedChannelsController, :index
    post "/networks/:network_id/featured_channels", FeaturedChannelsController, :create
    put "/networks/:network_id/featured_channels/:id", FeaturedChannelsController, :update
    delete "/networks/:network_id/featured_channels/:id", FeaturedChannelsController, :delete
    post "/reaper/run", ReaperController, :run
    post "/circuit/:network_id/reset", CircuitController, :reset

    # M-cluster M-6 (operator console users + credentials panes):
    get "/users", UsersController, :index
    patch "/users/:id", UsersController, :update
    # Admin-panel bucket 2 (2026-05-31): user CRUD + dedicated
    # password rotation endpoint (split from PATCH so the is_admin
    # toggle and password rotation stay independent verbs).
    post "/users", UsersController, :create
    delete "/users/:id", UsersController, :delete
    put "/users/:id/password", UsersController, :update_password
    get "/credentials", CredentialsController, :index
    patch "/credentials/:user_id/:network_id", CredentialsController, :update
    # Admin-panel bucket 3 (2026-05-31): credential bind / unbind via REST.
    post "/credentials", CredentialsController, :create
    delete "/credentials/:user_id/:network_id", CredentialsController, :delete
    # #2606 — the server `PASS` slot, its own pair of verbs for the same
    # reason `PUT /admin/users/:id/password` is split from `PATCH /users/:id`:
    # a write-only secret gets its own door, never a key on the generic
    # whitelist (#2107). GET reports set-ness only, never the value.
    get "/credentials/:user_id/:network_id/server_pass", CredentialsController, :server_pass
    put "/credentials/:user_id/:network_id/server_pass", CredentialsController, :update_server_pass

    # UX-6-B1 (2026-05-20): admin server-settings + uploads registry.
    # Settings cover the embedded image uploader (active_host pick +
    # per-file cap + global cap); uploads list/delete give the
    # operator disk-budget visibility + emergency removal.
    get "/settings", SettingsController, :index
    put "/settings", SettingsController, :update
    get "/uploads", UploadsController, :index
    delete "/uploads/:id", UploadsController, :delete

    # #215 — persisted IRC session-lifecycle log (read-only tail).
    get "/session_log", SessionLogController, :index
    # #1158 item 4 — the same log collapsed to one entry per session_id.
    # Backs the admin Sessions view's inactive rows: the log has no FK to
    # the subject, so it is the only trace of a session whose visitor was
    # purged. Literal segment, so it cannot shadow the tail route above.
    get "/session_log/sessions", SessionLogController, :sessions

    # #318 — live WS presence + per-pid visibility freshness snapshot.
    # Read-only diagnostic for the iOS stale-`:visible` push bug.
    get "/ws_presence", WSPresenceController, :index

    # #228 — vhost (source-bind) inventory + per-subject grants.
    get "/vhosts", VhostsController, :index
    # #257 — subject autocomplete backing the grant form (users + visitors).
    # Read-only; nests under `vhosts` so it rides the existing nginx
    # allowlist alt (no proxy change). No `GET /vhosts/:id` route exists, so
    # `/vhosts/subject_search` is unambiguous.
    get "/vhosts/subject_search", VhostsController, :subject_search
    post "/vhosts", VhostsController, :create
    patch "/vhosts/:id", VhostsController, :update
    delete "/vhosts/:id", VhostsController, :delete
    post "/vhosts/:id/grants", VhostsController, :grant
    delete "/vhosts/grants/:grant_id", VhostsController, :revoke
  end

  # E2E-ROBUSTNESS bucket D — test-only subject reset surface.
  # Compile-gated to dev/test Mix env. Prod release literally does
  # not contain the route (the if-block returns nil at compile time
  # so Phoenix's router macro never registers it).
  if Mix.env() in [:dev, :test] do
    scope "/admin/test", GrappaWeb.Admin do
      pipe_through [:api, :authn, :admin_authn]
      post "/reset-subject", TestResetSubjectController, :reset
      # #1078 — per-spec subject provisioning, the replacement for
      # reset-subject's restore-to-baseline. Both live here while the
      # suite migrates; reset-subject goes when the last spec does.
      post "/subject", TestSubjectController, :create
      delete "/subject/:name", TestSubjectController, :delete
    end
  end

  scope "/auth", GrappaWeb do
    pipe_through :api

    post "/login", AuthController, :login
    post "/totp/verify", AuthController, :verify_totp
    post "/passkeys/options", PasskeyController, :login_options
    post "/passkeys/verify", PasskeyController, :login_verify
    post "/passkeys/second-factor", PasskeyController, :second_factor_verify
    post "/passkeys/recover", PasskeyController, :recover
    # Visitor session-sharing consume — unauthenticated by design. The
    # signed one-shot token IS the auth credential. Verified +
    # one-shot-checked + visitor-existence-checked inside the
    # controller; failure modes collapse via FallbackController to
    # 400 / 401 / 404 / 410.
    post "/share/consume", ShareTokenController, :consume
  end

  # VAPID public key — push notifications cluster B2 (2026-05-14).
  # Unauthenticated by design: cic SW registers a PushSubscription
  # before user-session login, and the key is non-secret per W3C
  # Push spec (`applicationServerKey` is published material). The
  # downstream POST /push/subscriptions IS authenticated and binds
  # the subscription to the operator's user.
  scope "/push", GrappaWeb do
    pipe_through :api

    get "/vapid-public-key", PushVapidController, :show
  end

  # #447 — unauthenticated protocol + identity discovery. A third-party
  # client hits this FIRST to learn protocol_version / min_protocol_version
  # / server identity before authenticating or opening a WS, so it can
  # fail cleanly instead of misparsing frames. No :authn (pre-auth by
  # design; the payload carries no secrets). Rides the existing `api` alt
  # in the nginx REST allowlist (`infra/snippets/locations-api.conf`) —
  # same second-segment match as /api/uploads, so no proxy change was
  # needed (verified against the snippet, not assumed).
  scope "/api", GrappaWeb do
    pipe_through :api

    get "/config", ConfigController, :show
  end

  # GH #1196 — the account's credential-management surfaces, grouped so
  # the `:full_session` scope gate applies to all of them at once and a
  # sibling added later inherits it. Everything here can change what the
  # account IS; everything in the scope below only uses it.
  #
  # `GrappaWeb.RouterScopeTest` asserts the membership of this scope
  # against the router table, so a credential route added to the wrong
  # block fails the suite rather than shipping ungated.
  scope "/", GrappaWeb do
    # `:full_session` ahead of `:request_budget`: a scope refusal is
    # cheaper than metering the call that is about to be refused.
    pipe_through [:api, :authn, :full_session, :request_budget]

    get "/me/totp", TotpController, :show
    post "/me/totp/enrollment", TotpController, :start_enrollment
    post "/me/totp/enrollment/confirm", TotpController, :confirm_enrollment
    delete "/me/totp", TotpController, :delete
    get "/me/passkeys", PasskeyController, :index
    post "/me/passkeys/registration/options", PasskeyController, :registration_options
    post "/me/passkeys/registration", PasskeyController, :register
    post "/me/passkeys/mode/options", PasskeyController, :mode_options
    post "/me/passkeys/passwordless/recovery", PasskeyController, :prepare_passwordless
    post "/me/passkeys/passwordless/options", PasskeyController, :passwordless_options
    post "/me/passkeys/mode", PasskeyController, :set_mode
    delete "/me/passkeys/:id", PasskeyController, :delete

    # #157 — self-service account deletion: an explicit, IRREVERSIBLE
    # total wipe of the caller's OWN account + all state. Subject-routed
    # (user / visitor) in `Grappa.AccountDeletion`; admins + anon visitors
    # 403 (not offered self-delete). `/me` already rides the nginx
    # allowlist + the SW navigation denylist, so no proxy/SW change.
    # #1196 moved it into the gated block: it is strictly worse than the
    # password change the token is already refused.
    delete "/me", MeController, :delete

    # #1196 — the token surface itself. A token that could mint tokens
    # would make one leak permanent; a token that could list them would
    # break the shown-once contract. Both refusals come from the pipeline.
    get "/me/client-tokens", ClientTokenController, :index
    post "/me/client-tokens", ClientTokenController, :create
    delete "/me/client-tokens/:handle", ClientTokenController, :delete

    # Session-sharing mint. Returns a short-TTL Phoenix-signed token +
    # ISO8601 expires_at; the cic SPA wraps it in a shareable URL and the
    # consume endpoint lives under /auth above (unauthenticated by
    # design, since the signed token IS the credential there).
    #
    # #1353 — it belongs in THIS block, next to the token surface it
    # resembles: what the link yields on the receiving device is a
    # session for the same identity, so minting one is credential
    # management by definition and takes a full session. The signing
    # boundary (`GrappaWeb.ShareToken.mint/2`) states the same rule
    # independently of where the route is declared.
    post "/me/share-token", ShareTokenController, :mint

    # issue 2430 X1 — the blind pairing relay. In THIS block for the share
    # link's reason (#1353): what a pairing yields is one more device of
    # the account's E2E identity, which is credential management, so a
    # per-client token may not start or join one. Subject-wide, not under
    # `/networks/:id`: one pairing covers every network.
    post "/e2e/pairings", E2ePairingController, :create
    get "/e2e/pairings/offer", E2ePairingController, :offer
    post "/e2e/pairings/:id/join", E2ePairingController, :join
    post "/e2e/pairings/:id/messages", E2ePairingController, :post_message
    get "/e2e/pairings/:id/messages", E2ePairingController, :messages
    delete "/e2e/pairings/:id", E2ePairingController, :delete

    # issue 2219 — DETACH a network from the caller's own session: the
    # inverse `POST /session/networks` never had. Parks + quits the
    # network, then marks the credential detached; everything the subject
    # authored survives, and re-POSTing the slug restores it.
    #
    # In THIS block while its POST sibling rides the lighter pipeline
    # below, and the split follows the rule at the top of the scope
    # rather than tidiness. Accreting adds a binding a per-client token
    # may then use; detaching takes one away from every client the
    # account has, which is a change to what the account IS. The POST is
    # named in `RouterScopeTest`'s client-usable set as an exact route
    # for the same reason — a `/session/networks` PREFIX would have
    # swallowed this DELETE and asserted nothing about it.
    delete "/session/networks/:slug", SessionController, :detach_network
  end

  scope "/", GrappaWeb do
    pipe_through [:api, :authn, :request_budget]

    delete "/auth/logout", AuthController, :logout

    # #211 phase 4c — visitor multi-network ACCRETION: attach an additional
    # visitor_enabled network to the authenticated identity + spawn it.
    # Phase 6 (ruling C) relaxed the gate to any visitor (anon OR
    # registered) — the home-page "connect available network" affordance
    # drives it, still bounded by the visitor_enabled allowlist + per-IP
    # cap. Rides the existing `/session/` nginx allowlist entry (both :80
    # and :443) — no proxy change.
    #
    # #211 phase 6 — the #126 `POST /session/{disconnect,reconnect}` pair
    # is RETIRED. Visitors carry a real per-network connection_state now
    # (ruling D), so they park/reconnect via `PATCH /networks/:network_id`
    # like users; global disconnect-all is client-composed park-all.
    post "/session/networks", SessionController, :add_network

    get "/me", MeController, :show

    # #1679 — the one-round-trip boot envelope: networks + every network's
    # channel tree + each channel's head page. Replaces the `1 + N` fan-out
    # (`GET /networks` then one `GET /networks/:slug/channels` per network)
    # plus the per-channel `/messages` burst that followed it, which scaled
    # with the size of the account and tripped the operator's proxy
    # `limit_req` zone (31 × 503 on prod, none of them grappa's).
    #
    # TOP-LEVEL, alongside `/me`, not nested under `/networks`: it is not a
    # network-scoped resource — it answers ACROSS every network the subject
    # holds, so `Plugs.ResolveNetwork` (which resolves ONE `:network_id` and
    # asserts ownership of it) is the wrong pipeline by construction. Subject
    # scoping is `:authn` plus the subject-keyed reads inside.
    #
    # A GET, so `:request_budget` does not meter it (#630 self-gates to write
    # methods) — the same reason grappa never saw the burst this replaces.
    get "/boot", BootController, :index

    # Per-user settings — push notifications cluster B3 (2026-05-14).
    # Visitor-parity V4 (2026-05-15) lifted the user-only gate; both
    # registered users + visitors hit these endpoints. Persists into
    # the existing `user_settings.data` JSON column via
    # `Grappa.UserSettings` typed accessors. Future per-key accessors
    # plug in here as additional routes, not by widening /me.
    get "/me/settings/notification-prefs", UserSettingsController, :show_notification_prefs
    put "/me/settings/notification-prefs", UserSettingsController, :update_notification_prefs

    # UX-4 bucket M (2026-05-19) — image-upload TTL preference. Server
    # stores integer seconds; cic translates to/from the active host's
    # ttlOption tokens. `null` body / `null` response = "use the active
    # host's defaultTtl" sentinel. Per-key accessor lives in
    # `Grappa.UserSettings.{get,put}_upload_ttl_seconds`.
    get "/me/settings/upload-ttl-seconds", UserSettingsController, :show_upload_ttl_seconds
    put "/me/settings/upload-ttl-seconds", UserSettingsController, :update_upload_ttl_seconds

    # M2 — opt-in to grappa querying OTHER users' CTCP USERINFO profile
    # (the gender badge's source). Default false; no live-broadcast bridge
    # (see `Grappa.UserSettings.get_show_peer_profiles/1` doc) — a live
    # session picks it up on its next (re)spawn.
    get "/me/settings/show-peer-profiles", UserSettingsController, :show_show_peer_profiles
    put "/me/settings/show-peer-profiles", UserSettingsController, :update_show_peer_profiles

    # #1883 — the pre-upload confirm opt-in. Sits beside the upload-TTL pair
    # because the settings drawer renders both in the same "upload retention"
    # section; unlike show-peer-profiles it needs no session involvement, the
    # client reads it at upload time.
    get "/me/settings/upload-confirm-enabled", UserSettingsController, :show_upload_confirm_enabled

    put "/me/settings/upload-confirm-enabled",
        UserSettingsController,
        :update_upload_confirm_enabled

    # issue 2347 — the default ban type `/kb` and the Kickban menu entry build
    # their mask with. Like the upload confirm above, the client reads it and
    # composes the frame itself; the server only stores the choice.
    get "/me/settings/ban-mask-form", UserSettingsController, :show_ban_mask_form
    put "/me/settings/ban-mask-form", UserSettingsController, :update_ban_mask_form

    # #348 — the WS-disconnect -> upstream AWAY grace period, per subject.
    # ONE scalar carries three states: `null` = no preference (the
    # server-wide default applies), `0` = OFF (no timer is ever armed),
    # N = seconds. The `0` sentinel is translated to/from the context's
    # `:disabled` atom at this boundary and nowhere else.
    get "/me/settings/auto-away-debounce-seconds",
        UserSettingsController,
        :show_auto_away_debounce_seconds

    put "/me/settings/auto-away-debounce-seconds",
        UserSettingsController,
        :update_auto_away_debounce_seconds

    # issue 2150 — the remembered QUIT/PART message. Applied SERVER-side
    # when the subject leaves without giving a reason of their own, so the
    # stored default reaches the wire through every door and not only
    # through a client that happens to have hydrated it. `""` and `null`
    # both clear it.
    get "/me/settings/quit-part-reason", UserSettingsController, :show_quit_part_reason
    put "/me/settings/quit-part-reason", UserSettingsController, :update_quit_part_reason

    # issue 2150 — the reason the bouncer sends when IT marks the subject
    # away after the debounce above fires. Unlike its sibling this one is
    # carried on live session state, so a write re-tunes running sessions
    # over the settings bridge topic rather than waiting for a respawn.
    get "/me/settings/auto-away-reason", UserSettingsController, :show_auto_away_reason
    put "/me/settings/auto-away-reason", UserSettingsController, :update_auto_away_reason

    # #1894 — the suffix appended to the nick while that same auto-away is
    # held (`<nick>-away`), off unless the subject sets one. Carried on
    # live session state like the reason above, and retuned over the same
    # bridge topic.
    get "/me/settings/away-nick-suffix", UserSettingsController, :show_away_nick_suffix
    put "/me/settings/away-nick-suffix", UserSettingsController, :update_away_nick_suffix

    # #228 — per-subject vhost (source-bind) self-selection. GET returns
    # the allowed set (generally-available ∪ granted) + current selection
    # + pin; PUT persists a selection authz-clamped to the allowed set.
    # Rides the existing `/me` nginx allowlist (no proxy change).
    get "/me/settings/vhost", UserSettingsController, :show_vhost
    put "/me/settings/vhost", UserSettingsController, :update_vhost

    # #385 — user-defined command aliases. GET returns the subject's
    # `%{name => expansion}` map; PUT replaces it (body wrapped under an
    # `aliases` key so an empty map — "clear all" — is distinguishable from
    # a malformed request). Expansion + builtin-collision precedence are
    # client-side (cic owns DISPATCH); the server validates only structural
    # shape. Rides the existing `/me` nginx allowlist (no proxy change).
    get "/me/settings/aliases", UserSettingsController, :show_aliases
    put "/me/settings/aliases", UserSettingsController, :update_aliases

    # Issue 2584 — the order of cic's `/` menu. GET reads the subject's
    # `%{verb => count}`; POST counts one use of one verb and answers the
    # whole map. No broadcast (vjt's ruling): another device reads the
    # counts at its next (re)join of the user topic.
    get "/me/settings/command-counts", UserSettingsController, :show_command_counts
    post "/me/settings/command-counts", UserSettingsController, :increment_command_count

    # #449 — server-backed display preferences (timestamp format, colored
    # nicklist, per-channel presence filter) so a single account converges
    # its UI across devices. Full-map PUT wrapped under `display_prefs`;
    # tri-state presence pins (show/hide/unset) survive verbatim. Both
    # subjects (user + visitor). Rides the existing `/me` nginx allowlist
    # (no proxy change), like the sibling settings endpoints.
    get "/me/settings/display-prefs", UserSettingsController, :show_display_prefs
    put "/me/settings/display-prefs", UserSettingsController, :update_display_prefs

    # #75 — themes gallery + owned library + share-by-id + server-persisted
    # active theme. Every theme is public by id (share-link target); authz
    # (owner-or-admin edit/delete, rate-limited create/copy) lives in
    # `Grappa.Themes`. `/themes*` rides the new nginx `themes` REST alt;
    # `/me/theme` + `/me/themes` ride the existing `me` alt. `POST
    # /themes/background` (scope below, issue 2529) is a 2-segment literal
    # that never collides with `/themes/:id/*` (3-seg).
    get "/themes", ThemesController, :index
    get "/me/themes", ThemesController, :mine
    post "/themes", ThemesController, :create
    # #294 — built-in background catalog for the picker. A 2-segment literal
    # that MUST precede `/themes/:id` (else "backgrounds" is parsed as an id and
    # 404s). Static assets themselves are served by nginx at /backgrounds/*.
    get "/themes/backgrounds", ThemesController, :backgrounds
    # #299 — admin-only view of UNPUBLISHED system built-ins (stranded by an
    # unpublish), so an admin can re-publish them. Authz is in-context
    # (owner-or-admin, like every /themes verb) so it rides the existing
    # `themes` nginx alt — no proxy change, ships hot. A 2-segment literal that
    # MUST precede `/themes/:id` (else "unpublished" parses as an id).
    get "/themes/unpublished", ThemesController, :unpublished
    get "/themes/:id", ThemesController, :show
    patch "/themes/:id", ThemesController, :update
    delete "/themes/:id", ThemesController, :delete
    post "/themes/:id/publish", ThemesController, :publish
    post "/themes/:id/unpublish", ThemesController, :unpublish
    post "/themes/:id/copy", ThemesController, :copy

    get "/me/theme", MeThemeController, :show
    put "/me/theme", MeThemeController, :update

    get "/networks", NetworksController, :index

    # Push notifications cluster B1 (2026-05-14) — Web Push
    # subscription registry. User-only (visitors get :forbidden inside
    # the controller per the visitor-gating boundary). Powers the cic
    # PWA's notification opt-in dance: SW.pushManager.subscribe →
    # POST here → server stores endpoint+keys for B2's Push.Sender.
    get "/push/subscriptions", PushSubscriptionController, :index
    post "/push/subscriptions", PushSubscriptionController, :create
    # #964 — inline rename from the device row. The label is the only
    # user-writable field on a subscription.
    patch "/push/subscriptions/:id", PushSubscriptionController, :update
    delete "/push/subscriptions/:id", PushSubscriptionController, :delete

    # UX-6-B1 (2026-05-20): operator-visible settings snapshot, the
    # sibling of the upload door below.
    get "/api/server-settings", ServerSettingsController, :show
  end

  # issue 2529 — the routes that take a file, each in a scope of its own
  # so its multipart pipeline applies to it alone.
  scope "/", GrappaWeb do
    pipe_through [:api, :authn, :request_budget, :upload_body]

    # UX-6-B1 (2026-05-20): embedded uploader — authenticated POST.
    # Visitor OR user subject can upload; the cic ComposeBox triggers
    # this from the same picker/drag-drop/paste paths as litterbox.
    post "/api/uploads", UploadsController, :create
    # issue 2517: an end-to-end encrypted file's ciphertext. Always this
    # store, whatever the admin's active upload host: the receiving client
    # fetches it from its own origin.
    post "/api/uploads/encrypted", UploadsController, :create_encrypted
  end

  scope "/", GrappaWeb do
    pipe_through [:api, :authn, :request_budget, :multipart_body]

    # #75 — a theme's background image, from an upload or a URL.
    post "/themes/background", ThemesController, :background
  end

  # UX-6-B1 (2026-05-20): public file-fetch surface for embedded
  # uploads. NO `:authn` — the 26-char base32 slug carries 128 bits of
  # entropy and IS the access token (same model as litterbox.catbox.moe
  # public URLs). Slug-shape validation + soft-delete + expiry checks
  # collapse every miss to a uniform 404 with no oracle. Lives at
  # the top level (not `/api/`) so the URL is short + clean for
  # PRIVMSG bodies (`📸 https://host/uploads/<slug>`).
  #
  # issue 2127 (vjt ruling, 2026-09-14) — the accepted-DCC-file door, on
  # the SAME public surface and for the same reason. NO `:authn`, NO
  # `:resolve_network`: the 26-char base32 slug carries the same 128 bits
  # and IS the access token.
  #
  # It used to live under `/networks/:network_id` behind `:authn` +
  # `ResolveNetwork`, and that is the defect this closes rather than a
  # posture being relaxed for convenience. `Plugs.Authn` reads ONLY an
  # `authorization: Bearer` header — no cookie, no query param — cic keeps
  # its token in `localStorage`, and a scrollback link renders as
  # `<a target="_blank">`. A tap therefore opened a tab with no
  # `Authorization` header and collected a 401: the link in the delivery
  # row could not be used by the one person it was minted for.
  #
  # What makes the slug enough here is stronger than what makes it enough
  # for an upload: bytes only exist on this route because the operator
  # ACCEPTED this file from this nick (`Grappa.Dcc.Policy`) before a
  # socket was opened. The old comment's premise — "not something the
  # operator's user chose to publish" — described the OFFER, not the
  # accepted file.
  #
  # The trade is explicit: whoever holds the URL reads the file, with no
  # login, until `Grappa.Dcc.Reaper` expires it. That is the only
  # revocation, which is why the retention ceiling is a ruling. The
  # response headers (`DccFilesController`) carry the rest of the posture.
  #
  # `:slug[.ext]` — the extension is decoration minted off the peer's
  # declared filename; `GrappaWeb.Validation.slug_from_path/1` strips it
  # before any lookup, exactly as `/uploads/:slug` has since #418. One
  # route entry serves both spellings: Phoenix binds the whole segment.
  scope "/", GrappaWeb do
    pipe_through [:api]

    get "/uploads/:slug", UploadsController, :show
    get "/dcc_files/:slug", DccFilesController, :show
  end

  scope "/networks/:network_id", GrappaWeb do
    pipe_through [:api, :authn, :request_budget, :resolve_network]

    patch "/", NetworksController, :update

    # #211 phase 6 (ruling E, subsumes original #211) — per-network IRC
    # identity edit (nick/ident/realname) for BOTH subjects, live-applied
    # via internal reconnect. Rides the `/networks/:network_id`
    # ResolveNetwork pipeline (ownership built-in) + the `networks` nginx
    # allowlist — no proxy change.
    patch "/identity", NetworksController, :identity

    # KVIrc-style CTCP USERINFO profile (age/gender/location/languages/
    # custom) for BOTH subjects. Sibling of `/identity` rather than a key
    # on it — unlike identity, this never bounces the live upstream
    # connection (see `NetworksController.profile/2` doc). Same
    # ResolveNetwork pipeline (ownership) + no proxy change.
    patch "/profile", NetworksController, :profile

    # issue 2656 — the per-network keepnick switch, for BOTH subjects. Its
    # own resource rather than a key on `/profile` or on `PATCH /`: that
    # one is the `connection_state` transition, and this is neither a
    # profile field nor a state change. Same ResolveNetwork pipeline, so
    # ownership is asserted the same way.
    patch "/keep_nick", NetworksController, :keep_nick

    # M3a — own avatar removal; the upload (`PUT /avatar`) is in the scope
    # below, with its multipart pipeline (issue 2529).
    delete "/avatar", NetworksController, :delete_avatar

    # M3b — authenticated serving route for a cached PEER avatar
    # (`Grappa.Avatars`, keyed by `(network, folded nick)`). Deliberately
    # NOT the public `/uploads/:slug` shape — see
    # `NetworksController.peer_avatar/2` doc. Same ResolveNetwork
    # pipeline (ownership: any live credential on this network can view
    # any peer avatar cached for it).
    get "/peer_avatar/:slug", NetworksController, :peer_avatar

    # issue 2089 — the DCC consent surface. TWO nouns on purpose: an OFFER
    # is per-session memory whose hold runs out in minutes, a FILE is bytes
    # on disk with a retention the reaper enforces.
    #
    # ONLY the offer half is here. An offer is per-(subject, network)
    # session state — listing it, accepting it and refusing it all act on
    # a live `Session.Server`, so they need the ResolveNetwork ownership
    # proof every route above needs.
    #
    # 🔴 The FILE door left this scope in issue 2127 and is now
    # `GET /dcc_files/:slug` at top level, beside `GET /uploads/:slug`. Do
    # NOT move it back: this comment used to say the file door was
    # "deliberately NOT the public `/uploads/:slug` shape", and that rule
    # is retired. `:authn` reads only a bearer HEADER, so a tapped
    # scrollback link collected a 401 and the delivery row was unusable —
    # measured, and the whole of issue 2127's first defect. The consent is
    # the ACCEPT, which already happened before any byte was written; the
    # guard is the 26-char slug's 128 bits. See the top-level scope for
    # the full reasoning.
    # issue 2430 — an end-to-end encrypted query: the send door, and the
    # offline queue a peer's messages wait in (the user topic pushes each
    # as it is queued; these two let a client that was away fetch what
    # waits and acknowledge what it read), and the E2E identity a peer's
    # KEYREQ is answered from (multi-device: each device registers itself
    # and uploads its own keys, the master's signed list names them).
    # Per-network like everything here (a device has one identity per
    # network), so ResolveNetwork proves ownership; a `:did` route resolves
    # the device inside the subject, so another subject's is a 404.
    post "/e2e/messages", E2eController, :create
    post "/e2e/devices", E2eController, :register_device
    get "/e2e/devices", E2eController, :devices
    delete "/e2e/devices/:did", E2eController, :remove_device
    get "/e2e/devices/:did/inbox", E2eController, :inbox
    post "/e2e/devices/:did/inbox/ack", E2eController, :ack
    get "/e2e/devices/:did/keys", E2eController, :keys
    post "/e2e/devices/:did/keys", E2eController, :upload_keys
    post "/e2e/devices/:did/claim", E2eController, :claim
    post "/e2e/devices/:did/copies", E2eController, :copy
    put "/e2e/list", E2eController, :put_list
    get "/e2e/list", E2eController, :list
    delete "/e2e/keys", E2eController, :clear_keys
    # issue 2486 — asking a peer to start an encrypted chat, and the
    # answer. An `:id` route resolves the request inside the subject and the
    # network, so another subject's is a 404.
    get "/e2e/requests", E2eController, :requests
    post "/e2e/requests", E2eController, :ask
    post "/e2e/requests/:id/accept", E2eController, :accept
    post "/e2e/requests/:id/refuse", E2eController, :refuse
    delete "/e2e/requests/:id", E2eController, :dismiss

    get "/dcc_offers", DccOffersController, :index
    post "/dcc_offers/:offer_id/accept", DccOffersController, :accept
    delete "/dcc_offers/:offer_id", DccOffersController, :delete

    # #189 — on-connect perform list editor (raw IRC lines run SERVER-side
    # at 001, before the built-in identify + autojoin). Rides the same
    # ResolveNetwork pipeline (ownership) + the `networks` nginx allowlist
    # prefix (locations-api.conf) — no proxy change.
    get "/perform", NetworksController, :perform
    put "/perform", NetworksController, :update_perform

    # #124 — the per-network PASSWORD field (Settings -> General). A sibling of
    # `/identity` rather than a key on it: the password is WRITE-ONLY with its
    # own changeset, its own services-side validation, and leave-blank-to-keep
    # semantics that clash with identity's "blank clears to default". Same
    # ResolveNetwork pipeline, so ownership is asserted the same way.
    put "/password", NetworksController, :update_password

    # #1044 — the server PASS a password-gated network demands before
    # registration. A sibling of `/password` rather than a key on it: two
    # different secrets with two different destinations, which is the whole
    # point of the issue (one field editing both is the state it replaces).
    # Write-only like `/perform`'s `$oper_pass` — GET reports set-ness only.
    # Same ResolveNetwork pipeline, so ownership is asserted the same way.
    get "/server_pass", NetworksController, :server_pass
    put "/server_pass", NetworksController, :update_server_pass

    get "/channels", ChannelsController, :index
    post "/channels", ChannelsController, :create
    delete "/channels/:channel_id", ChannelsController, :delete
    post "/channels/:channel_id/topic", ChannelsController, :topic

    # #976 — refuse an inbound invite. Its own resource, NOT a verb hung off
    # `/channels/:channel_id`: an invite is an offer to a channel you are not
    # in, and the accept door is already `POST /channels` (a JOIN). Deleting
    # the OFFER is a different noun from deleting the MEMBERSHIP, and folding
    # it into the channel DELETE would mean one URL whose meaning depends on
    # server-side window state.
    delete "/invites/:channel_id", InvitesController, :delete

    get "/directory", DirectoryController, :index
    post "/directory/refresh", DirectoryController, :refresh

    # #85 — on-display read of operator-curated featured channels.
    get "/featured", FeaturedController, :index

    get "/channels/:channel_id/messages", MessagesController, :index
    post "/channels/:channel_id/messages", MessagesController, :create

    # #693 — gap probe: how many rows are there after `?after=<id>`. The
    # true size, uncapped, so cic can tell a drainable gap from one that
    # has to be abandoned in favour of the tail. Declared AFTER the
    # collection route: Phoenix matches in order and `/messages/count` has
    # its own segment count, so the two never shadow each other.
    get "/channels/:channel_id/messages/count", MessagesController, :count

    post "/channels/:channel_id/read-cursor", ReadCursorController, :create

    get "/channels/:channel_id/members", MembersController, :index

    get "/archive", ArchiveController, :index
    delete "/archive/:target", ArchiveController, :delete

    post "/nick", NickController, :create

    # #247 — /notify presence watch list. GET combines the DB list with
    # the live session presence map; mutations diff-sync the running
    # session's MONITOR/WATCH registration.
    get "/notify", NotifyController, :index
    post "/notify", NotifyController, :create
    delete "/notify/:nick", NotifyController, :remove
    delete "/notify", NotifyController, :clear

    # #162 — /ignore mask list, honoured server-side. Same scope as /notify
    # (per-network, `:resolve_network` collapses unknown/not-yours to 404) and
    # inherits the `/networks` client-usable prefix in RouterScopeTest, so no
    # allowlist edit — unlike a `/me` route, which is exact-listed.
    get "/ignores", IgnoresController, :index
    post "/ignores", IgnoresController, :create
    delete "/ignores/:mask", IgnoresController, :remove

    # issue 2143 — the per-network DCC auto-accept opt-in. Same scope as
    # /ignores for the same two reasons: the setting is per-(subject,
    # network), and `:resolve_network` is what turns an unknown or
    # someone-else's slug into a 404 before the action can write.
    #
    # `enabled: true` here means "auto-accept from peers I already have a
    # query window with on this network" — the opt-in is half the gate and
    # `Grappa.Session.Server` owns the other half. A door that could arm
    # auto-accept for ANY peer is the wide variant this slice did not
    # build, and there is deliberately no parameter for it.
    get "/dcc-auto-accept", DccAutoAcceptController, :show
    put "/dcc-auto-accept", DccAutoAcceptController, :update
  end

  scope "/networks/:network_id", GrappaWeb do
    pipe_through [:api, :authn, :request_budget, :resolve_network, :upload_body]

    # M3a — own avatar upload, sibling of `/profile` in the same sense
    # (never bounces the live upstream connection). Same ResolveNetwork
    # pipeline (ownership) + no proxy change; its body is parsed after
    # both, by `:upload_body` (issue 2529).
    put "/avatar", NetworksController, :avatar
  end

  # Test-only FORCE read-cursor surface. Compile-gated to dev/test Mix
  # env — the prod release literally does not contain the route (the
  # if-block returns nil at compile time so Phoenix's router macro never
  # registers it), same pattern as the reset-subject surface above.
  #
  # #233 made the production `POST .../read-cursor` advance-only. The e2e
  # cursor/divider/scroll specs must plant a mid-page (backward) cursor
  # to stage an unread-divider scenario, which `set/4` now correctly
  # refuses — so this sibling routes through `ReadCursor.force_set/4`
  # (bypasses the monotonic clamp) via `TestReadCursorController`. Same
  # `[:api, :authn, :resolve_network]` pipeline as the real route so the
  # specs keep seeding with the seeded user's own token.
  if Mix.env() in [:dev, :test] do
    scope "/networks/:network_id", GrappaWeb do
      pipe_through [:api, :authn, :resolve_network]

      post "/channels/:channel_id/read-cursor/force", TestReadCursorController, :force

      # issue 2430 — expire the caller's offline queue of encrypted messages
      # now, through the production sweep, so the e2e spec sees the
      # recipient-only "undeliverable" notice (`TestE2eInboxController`).
      post "/e2e/inbox/expire", TestE2eInboxController, :expire
    end
  end

  # #399 — embedded-frontend serving. Replicates nginx's `= /service-
  # worker.js` (no-cache) + `location / { try_files $uri /index.html; }`
  # (SPA history-mode fallback) so the BEAM self-serves the cicchetto
  # bundle without nginx. MUST be the LAST scope: the `/*path` glob
  # catches every GET not matched by an explicit route above (all
  # API/admin/uploads/healthz/push routes win by being registered
  # earlier; `/socket` is intercepted in the Endpoint), and the
  # Endpoint's `Plug.Static` already served the real asset files before
  # the router ran. `pipe_through []` — the SPA shell is public and must
  # not go through the `:api` JSON content-negotiation.
  scope "/", GrappaWeb do
    pipe_through []

    get "/service-worker.js", SpaController, :service_worker
    get "/*path", SpaController, :index
  end
end
