// The console of the administrator, and the names of the devices.
export default {
  /* src/AdminPane.tsx */
  // name of a group of tabs: what is happening now
  "admin.live": "Live",
  "admin.configuration": "Configuration",
  "admin.diagnostics": "Diagnostics",
  "admin.sessions": "Sessions",
  "admin.events": "Events",
  "admin.sessionLog": "Session Log",
  "admin.networks": "Networks",
  "admin.vhosts": "Vhosts",
  "admin.users": "Users",
  "admin.uploads": "Uploads",
  "admin.settings": "Settings",
  "admin.debug": "Debug",
  "admin.openActionsAria": "open actions",
  "admin.adminConsole": "admin console",

  /* src/admin/AdminNav.tsx */
  "adminNav.adminTabsAria": "admin tabs",

  /* src/admin/AdminStatus.tsx */
  // {message} is a code, or a line such as "save: {code}"; "↻ refresh" is the button adminToolbar.refresh
  "adminStatus.failedClickRefresh": "failed: {message} — click ↻ refresh to retry",
  "adminStatus.loading": "loading…",

  /* src/admin/AdminToolbar.tsx */
  "adminToolbar.refresh": "↻ refresh",

  /* src/AdminOverviewStats.tsx */
  "adminOverviewStats.hostLoadAverage":
    "host load average unavailable — the sampler did not answer",
  "adminOverviewStats.hostLoadAverage1":
    "host load average, 1 min. This jail shares the host kernel, so it is the HOST's load, not grappa's.",
  "adminOverviewStats.liveIrcSessionsTitle":
    "live IRC sessions (one per registered Session.Server pid)",
  "adminOverviewStats.visitorsLiveSessionsTitle":
    "visitors: live sessions over total rows in the database",
  "adminOverviewStats.hostGrappaRunsTitle": "the host this grappa runs on",
  // {load} is the load average of the machine, such as 0.42
  "adminOverviewStats.host": "host {load}",
  "adminOverviewStats.runningGrappaVersionTitle": "running grappa version",

  /* src/AdminSessionsTab.tsx */
  "adminSessions.disconnect": "Disconnect",
  "adminSessions.reconnect": "Reconnect",
  // ends the process of the session; Disconnect puts the session in pause
  "adminSessions.terminate": "Terminate",
  "adminSessions.confirmDisconnect": "Confirm disconnect",
  "adminSessions.confirmReconnect": "Confirm reconnect",
  "adminSessions.confirmTerminate": "Confirm terminate",
  // what was being done, then the code of the error; it fills {message} of adminStatus.failedClickRefresh
  "adminSessions.disconnectFailed": "disconnect: {code}",
  "adminSessions.reconnectFailed": "reconnect: {code}",
  "adminSessions.terminateFailed": "terminate: {code}",
  "adminSessions.delete": "delete: {code}",
  "adminSessions.refreshSessionsList": "refresh sessions list",
  "adminSessions.capacityPerNetwork": "Capacity per network",
  "adminSessions.liveCountsRegistry":
    "live_counts from the Registry — the same projection the admission policy uses",
  "adminSessions.network": "network",
  "adminSessions.visitors": "visitors",
  "adminSessions.users": "users",
  "adminSessions.perIpCap": "per-IP cap",
  // the same column on a phone: the label at the left of the value
  "adminSessions.perIp": "per-ip",
  "adminSessions.loading": "loading…",
  "adminSessions.sessions": "Sessions",
  "adminSessions.rowBackedStrictly":
    "row-backed and strictly live — parked and failed subjects are listed too, with live state joined on",
  "adminSessions.endedSessions": "Ended sessions ({n})",
  "adminSessions.noLiveSessions": "no live sessions",
  "adminSessions.sortSessionsAria": "sort sessions",
  // before the buttons of adminSubjectRows
  "adminSessions.sort": "sort",
  // only a screen reader says it, after the name of the button: "last seen, ascending"
  "adminSessions.ascending": ", ascending",
  "adminSessions.descending": ", descending",
  // head of a column: the nick, with its network under it
  "adminSessions.who": "who",
  "adminSessions.lastSeen": "last seen",
  "adminSessions.channels": "channels",
  "adminSessions.actions": "actions",
  // {who} is "user: alice" or "visitor: alice"
  "adminSessions.details": "details for {who}",
  "adminSessions.accountTitle": "account",
  // in place of the name of the network, when it is not known
  "adminSessions.network2": "network {id}",
  "adminSessions.noBrowserSessionTitle": "no browser session on record",
  "adminSessions.actionsAria": "actions for {who}",
  "adminSessions.actions2": "Actions ▾",
  "adminSessions.cancel": "Cancel",
  "adminSessions.restRecord": "the rest of the record",
  "adminSessions.closeSessionDetailsAria": "close session details",
  "adminSessions.deletesWholeVisitor": "deletes the whole visitor identity, on every network",
  "adminSessions.deleteVisitor": "Delete visitor",
  "adminSessions.confirmDeleteVisitor": "Confirm delete visitor",
  // {id} is the start of an identifier
  "adminSessions.noDbRow": "{id} (no DB row)",
  // in the column "last seen"
  "adminSessions.now": "now",
  // the value of "expires"
  "adminSessions.indefiniteNickserv": "indefinite (NickServ)",
  // a guest from before the expiry existed
  "adminSessions.indefiniteLegacy": "indefinite (legacy)",
  // the value of "expires"
  "adminSessions.expired": "expired",
  // the value of "expires"; {time} is a short duration such as 3d
  "adminSessions.expiresIn": "in {time}",
  "adminSessions.nothingLoggedBounded": "nothing logged (bounded ring — not proof it never ran)",
  // label of a detail; its value is a code of the server, such as parked
  "adminSessions.connection": "connection",
  // the value of "connection"
  "adminSessions.noDbRow2": "no DB row",
  // label of a detail: the state of the process
  "adminSessions.live": "live",
  // the value of "live"
  "adminSessions.beamNoPid": "BEAM has no pid",
  // the value of "live"
  "adminSessions.alive": "alive",
  // the value of "live"
  "adminSessions.pidRegisteredBut": "pid registered but dead",
  "adminSessions.ip": "ip",
  // the IRC server that the session is connected to
  "adminSessions.upstream": "upstream",
  "adminSessions.lastEvent": "last event",
  // label of a detail; its value is why the session ended and how long it lasted
  "adminSessions.ended": "ended",
  // of the process: how many messages wait in it
  "adminSessions.mailbox": "mailbox",
  "adminSessions.memory": "memory",
  // label of a detail; its value is the names of the fields that the process did not give in time
  "adminSessions.degraded": "degraded",
  "adminSessions.expires": "expires",
  // label of a detail: when the guest came for the first time
  "adminSessions.joined": "joined",

  /* src/lib/adminSubjectRows.ts */
  // the three buttons after adminSessions.sort
  "adminSubjectRows.lastActive": "last active",
  "adminSubjectRows.lastJoined": "last joined",
  "adminSubjectRows.lastSeen": "last seen",

  /* src/AdminEndedSessionsPage.tsx */
  "adminEndedSessions.backSessionsListAria": "back to the sessions list",
  "adminEndedSessions.sessions": "← Sessions",
  "adminEndedSessions.endedSessions": "Ended sessions",
  // the tab admin.sessionLog
  "adminEndedSessions.lifecycleLog": "From the lifecycle log",
  "adminEndedSessions.boundedBestEffort":
    "a bounded, best-effort ring — an absent row is not evidence the session never ran, and a last event that is not a disconnect means the log never saw the end",
  // the subject is the user or the guest that the session was of
  "adminEndedSessions.logRemembersNo": "the log remembers no session whose subject is gone",
  "adminEndedSessions.who": "who",
  "adminEndedSessions.lastEvent": "last event",
  // head of a column: date and time of the last event
  "adminEndedSessions.at": "at",
  // head of a column: a duration
  "adminEndedSessions.lasted": "lasted",
  // head of a column: the reason of the disconnection
  "adminEndedSessions.how": "how",
  // in place of the name of the network, when it is not known
  "adminEndedSessions.network": "network {id}",
  // {id} is the start of an identifier
  "adminEndedSessions.noNickLogged": "{id} (no nick logged)",

  /* src/admin/sessionLogFormat.ts */
  // why a session ended; clean: the connection was closed in the regular way
  "sessionLogFormat.clean": "{reason} (clean)",
  "sessionLogFormat.unclean": "{reason} (unclean)",
  // it fills {reason} above
  "sessionLogFormat.noReasonRecorded": "no reason recorded",
  // {ended} is the sentence above with its reason; {time} is a duration such as 3h12m
  "sessionLogFormat.lasted": "{ended}, lasted {time}",

  /* src/AdminSessionLogTab.tsx */
  "adminSessionLog.refreshSessionLog": "refresh session log",
  "adminSessionLog.sessionLifecycle": "Session lifecycle",
  "adminSessionLog.restSnapshotMerged": "REST snapshot merged with the live channel feed",
  "adminSessionLog.noSessionLog": "no session log entries yet",
  "adminSessionLog.sessionIdTitle": "session id",
  // from here to "nick changed": the names of the events of a session
  "adminSessionLog.connected": "connected",
  // the IRC server accepted nick and user: the connection is complete
  "adminSessionLog.registered": "registered",
  // to NickServ
  "adminSessionLog.identified": "identified",
  "adminSessionLog.deidentified": "de-identified",
  "adminSessionLog.disconnected": "disconnected",
  // the wait before a new try to connect
  "adminSessionLog.backoff": "reconnect backoff",
  "adminSessionLog.nickChanged": "nick changed",
  // how the connection was closed: before the reason, "clean — Quit: bye — up 3h"
  "adminSessionLog.disconnectedClean": "clean",
  "adminSessionLog.disconnectedUnclean": "unclean",
  // how long the session had been connected
  "adminSessionLog.disconnectedUp": "up {time}",
  // {time} is a short duration such as 5000ms
  "adminSessionLog.backoffRetry": "retry in {time}",
  "adminSessionLog.backoffRetryAttempt": "retry in {time} (attempt {n})",
  "adminSessionLog.backoffRetryScheduled": "retry scheduled",
  "adminSessionLog.backoffRetryScheduledAttempt": "retry scheduled (attempt {n})",
  // the nick before the change
  "adminSessionLog.nickChangedWas": "was {nick}",

  /* src/AdminEventsTab.tsx */
  "adminEvents.adminEventStream": "Admin event stream",
  "adminEvents.liveNoRefresh": {
    one: "live, no refresh — last {n} event, newest first",
    other: "live, no refresh — last {n} events, newest first",
  },
  "adminEvents.noEventsYet": "no events yet",
  // {event} is one of the whole sentences below, {name} the administrator who did it: "network azzurra created by vjt"
  "adminEvents.by": "{event} by {name}",
  // the circuit breaker: after too many failures grappa stops connecting to that network for a while; threshold and cooldown are names of fields
  "adminEvents.circuitOpen":
    "circuit OPEN for {network} (threshold={threshold}, cooldown={cooldown}ms)",
  // {reason} is a code
  "adminEvents.circuitClose": "circuit closed for {network} ({reason})",
  "adminEvents.circuitReset": "circuit RESET for {network}",
  // {flow} and {error} are codes, such as login_fresh and ip_cap_exceeded
  "adminEvents.capacityReject": "{flow} flow rejected on {network} — {error}",
  "adminEvents.capacityRejectIp": "{flow} flow rejected on {network} — {error} (ip {ip})",
  // {visitor} is the nick of a guest, or an identifier
  "adminEvents.visitorDeleted": "{visitor} deleted",
  // removed by the automatic cleaning
  "adminEvents.visitorReaped": "{visitor} reaped (TTL expired)",
  "adminEvents.visitorShareTokenMinted": "share link minted for {visitor} by {name}",
  "adminEvents.userShareTokenMinted": "{name} minted a share link for their own session",
  // the automatic cleaning of the guests whose time is over
  "adminEvents.reaperSwept": {
    one: "reaper swept {n} visitor",
    other: "reaper swept {n} visitors",
  },
  // {slug} is the name of the file in its address, {subject} is "user:" or "visitor:" and an identifier
  "adminEvents.uploadReaped": "upload {slug} reaped ({subject})",
  "adminEvents.uploadsSwept": {
    one: "uploads reaper swept {n} upload",
    other: "uploads reaper swept {n} uploads",
  },
  // {subject} is "user:" or "visitor:" and an identifier
  "adminEvents.sessionDisconnected": "{subject} @ {network} disconnected",
  "adminEvents.sessionTerminated": "{subject} @ {network} terminated",
  // the three words before "=" are names of fields
  "adminEvents.networkCapsUpdated":
    "{network} caps: visitorSessions={visitors}, userSessions={users}, perIp={perIp}",
  // how many are connected, and the limit
  "adminEvents.capCountsChanged":
    "{network} live: visitors={visitors}/{visitorsCap}, users={users}/{usersCap}",
  "adminEvents.userCreated": "user {user} created",
  "adminEvents.userCreatedAdmin": "user {user} (admin) created",
  // is_admin is the name of a field, {value} is true or false
  "adminEvents.userUpdated": "user {user} is_admin={value}",
  "adminEvents.userPasswordChanged": "user {user} password rotated",
  "adminEvents.userDeleted": "user {user} deleted",
  "adminEvents.networkCreated": "network {network} created",
  "adminEvents.networkDeleted": "network {network} deleted",
  // {server} is host:port, with " +tls" after it when the connection is encrypted
  "adminEvents.serverAdded": "server {server} added to {network}",
  "adminEvents.serverUpdated": "server {server} updated on {network}",
  "adminEvents.serverRemoved": "server {server} removed from {network}",
  // the user may use that network now, with that nick
  "adminEvents.credentialBound": "{user} bound to {network} as {nick}",
  // {action} is a code: left_alone, spawned or stopped
  "adminEvents.credentialUpdated": "{user}@{network} credential updated ({action})",
  "adminEvents.credentialUnbound": "{user} unbound from {network}",
  // too many wrong passwords; {time} is a short duration such as 15m
  "adminEvents.loginThrottled": "login throttled: {ip} hit {failures} failures in {time}",
  // it fills {ip} above
  "adminEvents.loginThrottledUnknown": "(unknown ip)",
  // what was counted, in brackets after the sentence above: "[password, per-account]"
  "adminEvents.throttlePerAccount": "per-account",
  "adminEvents.throttlePerAddress": "per-address",
  // {subject} is "user" or "visitor" and an identifier
  "adminEvents.webSessionSevered":
    "web session severed for flood: {subject} hit {failures} over-budget requests in {time}",

  /* src/AdminNetworksTab.tsx */
  "adminNetworks.networkDoesNot":
    "a network that does not accept visitors has nobody to autoconnect — allow visitors first",
  // two numbers; {cap} can be ∞
  "adminNetworks.liveVisitorSessionsCapTitle": "{live} live visitor sessions of {cap} cap",
  "adminNetworks.liveUserSessionsCapTitle": "{live} live user sessions of {cap} cap",
  // the lines that end in {code} say what was being done, then the code of the error; they fill {message} of adminStatus.failedClickRefresh
  "adminNetworks.saveInvalidCap": "save: invalid cap value for {network}",
  "adminNetworks.save": "save: {code}",
  "adminNetworks.reset": "reset: {code}",
  "adminNetworks.reap": "reap: {code}",
  "adminNetworks.create": "create: {code}",
  "adminNetworks.deleteCouldNot": "delete ({network}): could not count messages — {code}",
  "adminNetworks.countingMessages": "Counting messages…",
  // the button that confirms: the messages are lost with the network
  "adminNetworks.deleteNetwork": {
    one: "Delete network and {n} message",
    other: "Delete network and {n} messages",
  },
  // {n} counts registered users and guests together; Sessions is the tab admin.sessions
  "adminNetworks.deleteBoundCredential": {
    one: "delete ({network}): {n} user or visitor still has access. If a user, remove the access on their page; if a visitor, delete them in Sessions",
    other:
      "delete ({network}): {n} users or visitors still have access. Remove the access of users on their pages, and delete visitors in Sessions",
  },
  "adminNetworks.delete": "delete ({network}): {code}",
  "adminNetworks.servers": "servers ({network}): {code}",
  "adminNetworks.featured": "featured ({network}): {code}",
  "adminNetworks.addFeaturedInvalid": "add featured: invalid position",
  "adminNetworks.addFeatured": "add featured ({network}): {code}",
  "adminNetworks.updateFeatured": "update featured ({channel}): {code}",
  "adminNetworks.deleteFeatured": "delete featured ({channel}): {code}",
  "adminNetworks.addServerInvalid": "add server: invalid port",
  "adminNetworks.addServer": "add server ({network}): {code}",
  // {server} is host:port
  "adminNetworks.updateServer": "update server ({server}): {code}",
  // the address that grappa connects from
  "adminNetworks.setSource": "set source ({server}): {code}",
  "adminNetworks.deleteServer": "delete server ({server}): {code}",
  "adminNetworks.networks": "Networks",
  // "Sweep visitors" is the button below
  "adminNetworks.capsDbIntent":
    "caps are DB intent, the live counts beside them come from the Registry — Sweep visitors runs the expired-visitor reaper now",
  "adminNetworks.sweepVisitors": "Sweep visitors",
  "adminNetworks.confirmSweep": "Confirm sweep",
  "adminNetworks.refreshNetworksList": "refresh networks list",
  "adminNetworks.reaperSweptVisitor": {
    one: "reaper swept {n} visitor",
    other: "reaper swept {n} visitors",
  },
  "adminNetworks.createNetwork": "Create network",
  // the short name of the network, as in /connect
  "adminNetworks.slugPlaceholder": "slug",
  "adminNetworks.slugAria": "slug",
  "adminNetworks.create2": "Create",
  "adminNetworks.noNetworks": "no networks",
  "adminNetworks.expandRowServer": "expand a row for its server pool and featured channels",
  // head of the first column
  "adminNetworks.slug": "slug",
  // two numbers: how many are connected, and the limit
  "adminNetworks.visitorsLiveCap": "visitors (live/cap)",
  "adminNetworks.maxVisitorSessions": "max visitor sessions",
  "adminNetworks.visitorsAllowed": "visitors allowed",
  // guests are connected to this network without asking
  "adminNetworks.autoconnect": "autoconnect",
  "adminNetworks.usersLiveCap": "users (live/cap)",
  "adminNetworks.maxUserSessions": "max user sessions",
  "adminNetworks.maxPerIp": "max per ip",
  "adminNetworks.services": "services",
  // the circuit breaker: see adminEvents.circuitOpen
  "adminNetworks.circuit": "circuit",
  "adminNetworks.actions": "actions",
  "adminNetworks.save2": "Save",
  "adminNetworks.resetCircuit": "Reset Circuit",
  "adminNetworks.confirmResetCircuit": "Confirm reset circuit",
  "adminNetworks.delete2": "Delete",
  "adminNetworks.serverPoolFeatured": "server pool and featured channels for this network",
  "adminNetworks.collapseAria": "collapse {network}",
  // a checkbox
  "adminNetworks.visitorsAllowedAria": "visitors allowed for {network}",
  // a checkbox
  "adminNetworks.autoconnectVisitorsAria": "autoconnect visitors for {network}",
  // a box for a number
  "adminNetworks.maxVisitorSessionsAria": "max visitor sessions for {network}",
  "adminNetworks.maxUserSessionsAria": "max user sessions for {network}",
  "adminNetworks.maxPerIpAria": "max per ip for {network}",
  // which software its NickServ and ChanServ are
  "adminNetworks.servicesFlavorAria": "services flavor for {network}",
  // nobody has said yet which services the network has
  "adminNetworks.unclassified": "unclassified",
  "adminNetworks.unlimitedPlaceholder": "unlimited",
  "adminNetworks.failuresTitle": "failures={n}",
  // OPEN is the state of the circuit, a code as "closed"
  "adminNetworks.openRetryS": "OPEN (retry in {time})",
  "adminNetworks.servers2": "Servers",
  "adminNetworks.hostPlaceholder": "host",
  "adminNetworks.hostAria": "host",
  "adminNetworks.portPlaceholder": "port",
  "adminNetworks.portAria": "port",
  "adminNetworks.tls": "TLS",
  // the address that grappa connects from
  "adminNetworks.sourcePlaceholder": "source",
  "adminNetworks.sourceAria": "source",
  "adminNetworks.addServer2": "Add server",
  "adminNetworks.noServers": "no servers",
  "adminNetworks.hostPort": "host:port",
  // the same column on a phone: the label at the left of the value
  "adminNetworks.host": "host",
  "adminNetworks.tls2": "tls",
  "adminNetworks.priority": "priority",
  // head of a column, for a server and for a channel; the value is yes or no
  "adminNetworks.enabled": "enabled",
  // head of a column: the address that grappa connects from
  "adminNetworks.source": "source",
  "adminNetworks.yes": "yes",
  "adminNetworks.no": "no",
  "adminNetworks.unsetPlaceholder": "unset",
  // {server} is host:port
  "adminNetworks.outboundSourceAria": "outbound source for {server}",
  "adminNetworks.disableTls": "Disable TLS",
  "adminNetworks.enableTls": "Enable TLS",
  "adminNetworks.confirmDelete": "Confirm delete",
  // the channels that the home page proposes
  "adminNetworks.featuredChannels": "Featured channels",
  "adminNetworks.channelAria": "channel",
  "adminNetworks.channelPlaceholder": "#channel",
  "adminNetworks.descriptionPlaceholder": "description",
  "adminNetworks.descriptionAria": "description",
  "adminNetworks.positionPlaceholder": "position",
  "adminNetworks.positionAria": "position",
  "adminNetworks.addFeatured2": "Add featured",
  "adminNetworks.noFeaturedChannels": "no featured channels",
  "adminNetworks.channel": "channel",
  "adminNetworks.description": "description",
  "adminNetworks.position": "position",
  "adminNetworks.disable": "Disable",
  "adminNetworks.enable": "Enable",

  /* src/AdminUsersTab.tsx */
  // the lines that end in {error} say what was being done, then the code of the error; they fill {message} of adminStatus.failedClickRefresh
  "adminUsers.create": "create: {error}",
  "adminUsers.toggleAdmin": "toggle admin ({user}): {error}",
  "adminUsers.rotatePassword": "rotate password ({user}): {error}",
  "adminUsers.delete": "delete ({user}): {error}",
  "adminUsers.refreshUsersList": "refresh users list",
  "adminUsers.createUser": "Create user",
  "adminUsers.namePlaceholder": "name",
  "adminUsers.nameAria": "name",
  "adminUsers.passwordPlaceholder": "password",
  "adminUsers.passwordAria": "password",
  // a checkbox: the new user will be an administrator
  "adminUsers.adminCheckbox": "admin",
  "adminUsers.create2": "Create",
  "adminUsers.noUsers": "no users",
  "adminUsers.accounts": "Accounts",
  "adminUsers.liveSessionsRegistry": "live sessions is the Registry count, not a DB column",
  "adminUsers.name": "name",
  // head of a column; the value is yes or no
  "adminUsers.admin": "admin",
  "adminUsers.liveSessions": "live sessions",
  // when the account was created
  "adminUsers.inserted": "inserted",
  "adminUsers.actions": "actions",
  "adminUsers.details": "details for {user}",
  "adminUsers.yes": "yes",
  "adminUsers.no": "no",
  "adminUsers.networks": "Networks",
  // the user is no longer an administrator
  "adminUsers.demote": "Demote",
  // the user becomes an administrator
  "adminUsers.promote": "Promote",
  "adminUsers.rotatePassword2": "Rotate password",
  "adminUsers.delete2": "Delete",
  "adminUsers.confirmDelete": "Confirm delete",
  "adminUsers.columnsTableDrops": "the columns the table drops on a phone",
  "adminUsers.closeUserDetailsAria": "close user details",
  "adminUsers.rotatePassword3": "Rotate password for {user}",
  "adminUsers.cancelPasswordRotationAria": "cancel password rotation",
  "adminUsers.newPasswordPlaceholder": "new password",
  "adminUsers.newPasswordAria": "new password for {user}",
  // the button that changes the password
  "adminUsers.rotate": "Rotate",
  "adminUsers.cancel": "Cancel",

  /* src/AdminUserPage.tsx */
  // {method} is a code, such as sasl; this page does not offer it
  "adminUser.setElsewhere": "{method} (set elsewhere)",
  "adminUser.remove": "remove {network}: {error}",
  "adminUser.backUsersListAria": "back to the users list",
  "adminUser.users": "← Users",
  // a badge beside the name of the user
  "adminUser.admin": "admin",
  "adminUser.networks": "Networks",
  // CONNECTION and LIVE are the first and the second badge beside the name of each network
  "adminUser.oneSectionPer":
    "one section per configured network — tick to give this user access; CONNECTION is the DB state, LIVE is the BEAM pid, and they can disagree",
  "adminUser.refreshUsersNetworksAria": "refresh this user's networks",
  "adminUser.refresh": "Refresh",
  "adminUser.noNetworksConfigured": "no networks are configured on this server",
  // a checkbox
  "adminUser.mayUseAria": "{user} may use {network}",
  // a badge: the state of the process of the session
  "adminUser.beamNoPid": "BEAM has no pid",
  "adminUser.alive": "alive",
  "adminUser.pidDead": "pid dead",
  // {action} is a code: left_alone, spawned, stopped or not_spawned
  "adminUser.session": "session: {action}",
  "adminUser.removesUsersCredential":
    "removes this user's credential for {network} and stops its session",
  "adminUser.removeAccess": "Remove access",
  "adminUser.cancel": "Cancel",
  "adminUser.settings": "{network} settings",
  "adminUser.nick": "nick",
  "adminUser.realname": "realname",
  "adminUser.saslUser": "sasl user",
  "adminUser.authMethod": "auth method",
  "adminUser.password": "password",
  "adminUser.blankLeavesStored": "blank leaves the stored one alone",
  "adminUser.save": "Save",

  /* src/AdminVhostsTab.tsx */
  "adminVhosts.poolVhostsAlways": "in-pool vhosts are always generally available",
  // the lines that end in {code} say what was being done, then the code of the error; they fill {message} of adminStatus.failedClickRefresh
  "adminVhosts.create": "create: {code}",
  "adminVhosts.update": "update ({address}): {code}",
  "adminVhosts.delete": "delete ({address}): {code}",
  "adminVhosts.grant": "grant ({address}): {code}",
  "adminVhosts.revoke": "revoke ({address}): {code}",
  "adminVhosts.refreshVhostsList": "refresh vhosts list",
  "adminVhosts.createVhost": "Create vhost",
  "adminVhosts.addressesComeHosts":
    "addresses come from the host's bindable literals, not free text",
  "adminVhosts.addressAria": "address",
  "adminVhosts.everyBindableAddress": "every bindable address is already configured",
  "adminVhosts.chooseAddress": "choose an address",
  // a checkbox: the vhost is one of those that a user gets by chance
  "adminVhosts.poolCheckbox": "in pool",
  // a checkbox: every user may choose the vhost
  "adminVhosts.publicCheckbox": "public",
  "adminVhosts.create2": "Create",
  "adminVhosts.noVhosts": "no vhosts",
  // title of the list of the vhosts
  "adminVhosts.pool2": "Pool",
  "adminVhosts.eachAddressCarries": "each address carries its grants in the row beneath it",
  "adminVhosts.address": "address",
  // head of a column; the value is yes or no
  "adminVhosts.pool": "in pool",
  // head of a column; the value is yes or no
  "adminVhosts.public": "public",
  "adminVhosts.actions": "actions",
  // a checkbox
  "adminVhosts.poolAria": "in pool for {address}",
  // a checkbox
  "adminVhosts.publicAria": "public for {address}",
  "adminVhosts.yes": "yes",
  "adminVhosts.no": "no",
  "adminVhosts.delete2": "Delete",
  "adminVhosts.confirmDelete": "Confirm delete",
  // who may use a vhost that is not public
  "adminVhosts.grants": "Grants",
  "adminVhosts.addGrant": "Add grant",
  "adminVhosts.noGrants": "no grants",
  // head of a column; its value is a code: user or visitor
  "adminVhosts.subjectType": "subject type",
  // head of a column: the user or the guest who may use the vhost
  "adminVhosts.subject": "subject",
  "adminVhosts.revoke2": "Revoke",
  "adminVhosts.confirmRevoke": "Confirm revoke",

  /* src/AdminUploadsTab.tsx */
  // two sizes: "120 MB of 10 GB"
  "adminUploads.of": "{used} of {cap}",
  "adminUploads.ofPercent": "{used} of {cap} ({percent}%)",
  // in the column "expires"
  "adminUploads.never": "never",
  // in the column "state": the file is there
  "adminUploads.live": "live",
  // {time} is a date with its hour: 2026-12-24 01:30
  "adminUploads.deleted": "deleted {time}",
  "adminUploads.file": "file",
  // the name of the file in its address
  "adminUploads.slug": "slug",
  "adminUploads.type": "type",
  "adminUploads.size": "size",
  // head of a column: the user or the guest who uploaded the file
  "adminUploads.subject": "subject",
  "adminUploads.expires": "expires",
  "adminUploads.state": "state",
  "adminUploads.actions": "actions",
  // what was being done, then the code of the error; it fills {message} of adminStatus.failedClickRefresh
  "adminUploads.delete": "delete ({slug}): {code}",
  "adminUploads.refreshUploadsList": "refresh uploads list",
  "adminUploads.diskBudget": "Disk budget",
  "adminUploads.liveBytesAgainst":
    "live bytes against the global upload cap — soft-deleted rows no longer count",
  "adminUploads.noUploads": "no uploads",
  // title of the list of the files
  "adminUploads.registry": "Registry",
  "adminUploads.moderatedRowsStay":
    "moderated rows stay listed with their deletion time — this is the audit trail",
  "adminUploads.delete2": "Delete",
  "adminUploads.confirmDelete": "Confirm delete",

  /* src/AdminSettingsTab.tsx */
  // in the list of the delays: the one written in the configuration of the server
  "adminSettings.serverConfig": "server config",
  // {time} is "30 seconds", "5 minutes" or "off"
  "adminSettings.serverConfig2": "server config ({time})",
  "adminSettings.imagePerFile": "Image per-file cap (MB)",
  "adminSettings.videoPerFile": "Video per-file cap (MB)",
  "adminSettings.documentPerFile": "Document per-file cap (MB)",
  "adminSettings.audioPerFile": "Audio per-file cap (MB)",
  "adminSettings.globalCapGb": "Global cap (GB)",
  "adminSettings.videoMaxDuration": "Video max duration (s)",
  "adminSettings.perTransferCap": "Per-transfer cap (MiB)",
  // the space for all the files received by DCC
  "adminSettings.spoolBudgetGib": "Spool budget (GiB)",
  "adminSettings.mustPositive": "must be positive",
  "adminSettings.refreshSettings": "refresh settings",
  "adminSettings.settings": "Settings",
  "adminSettings.serverWideUpload": "Server-wide upload, DCC and auto-away settings",
  "adminSettings.error": "error: {code}",
  "adminSettings.loadingSettings": "loading settings…",
  "adminSettings.uploads": "Uploads",
  "adminSettings.appliesEveryNetwork": "Applies to every network on this server",
  // where the uploaded files go
  "adminSettings.activeHost": "Active host",
  "adminSettings.invalidValue": "invalid value",
  "adminSettings.embeddedServer": "embedded (this server)",
  "adminSettings.litterboxCatboxMoe": "litterbox.catbox.moe",
  "adminSettings.dcc": "DCC",
  "adminSettings.transferCeilingsDcc": "Transfer ceilings for the DCC spool",
  "adminSettings.autoAway": "Auto-away",
  "adminSettings.defaultUsersWho": "Default for users who have not chosen one",
  "adminSettings.defaultDelay": "Default delay",
  // in the list of the delays: no automatic away
  "adminSettings.off": "off",
  "adminSettings.saving": "saving…",
  "adminSettings.save": "save",
  "adminSettings.saved": "saved",
} as const;
