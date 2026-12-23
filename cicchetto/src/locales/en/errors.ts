// Errors, and the banners at the top of the page.
export default {
  "bannerSlot.dismissNotificationAria": "Dismiss notification",

  "errorBanners.connectionAppStatusAria": "Connection and app status",

  "api.visitor": "Visitor",

  "bundleHash.newVersionAvailable":
    "New version available — current {current} → available {available}.",

  // in the place of {version}, when the app does not know its own
  "bundleHash.unknown": "unknown",

  "bundleRefreshNotice.updated": "Updated to {version}",
  "bundleRefreshNotice.still": "Still on {version}",

  // {reason} is a sentence of its own, with its full stop
  "channelJoin.couldntJoin": "Couldn't join {channel} on {network}: {reason}",
  "channelJoin.joinChannel": "Join channel",
  "channelJoin.disconnectedReconnectJoin":
    "{network} is disconnected. Reconnect it and join {channel}?",
  "channelJoin.join": "Join {channel}?",
  "channelJoin.reconnectJoin": "Reconnect and join",
  "channelJoin.join2": "Join",

  "clipboard.browserOnlyAllows":
    "This browser only allows copying over a secure (HTTPS) connection. Select the text and copy it by hand.",

  // in the place of the close code, when there is none
  "errorBanners.unknown": "unknown",
  "errorBanners.websocketConnectionFailing": {
    one: "WebSocket connection failing — close code {code} ({n} consecutive error).",
    other: "WebSocket connection failing — close code {code} ({n} consecutive errors).",
  },
  "errorBanners.websocketFailingReason": {
    one: "WebSocket connection failing — close code {code}: {reason} ({n} consecutive error).",
    other: "WebSocket connection failing — close code {code}: {reason} ({n} consecutive errors).",
  },
  // in the place of {reason} in the next text
  "errorBanners.unknownError": "unknown error",
  "errorBanners.serviceWorkerRegistration":
    "Service worker registration failed — {reason}. Offline mode and push notifications are unavailable.",
  "errorBanners.appearOfflineReconnecting":
    "You appear to be offline — reconnecting automatically when the network returns.",
  "errorBanners.dismiss": "Dismiss",
  "errorBanners.actionHint": "Refresh",
  "errorBanners.enablePushNotifications": "Enable push notifications?",
  "errorBanners.actionHintOf": "of course!",
  "errorBanners.dismissDecline": "Decline push notifications",
  "errorBanners.invitingDeclinesQuietly":
    "{nick} is inviting you to {channel}. × declines it quietly — nothing is sent to the IRC server.",
  "errorBanners.actionHintJoin": "Join",
  "errorBanners.dismissDeclineThe":
    "Decline the invite to {channel} — nothing is sent to the IRC server",
  "errorBanners.offeringFileSenders":
    "{nick} is offering you a file: {file} ({size}, the sender's claim). Accepting downloads it to grappa, not to this device; when the transfer finishes, a link to it arrives in your scrollback.",
  "errorBanners.actionHintAccept": "Accept",
  "errorBanners.dismissRefuse": "Refuse the file {file} from {nick}",
  "errorBanners.anotherDevicesAdding":
    "Another of your devices is adding a browser to your encrypted chats.",
  "errorBanners.actionHintPair": "Pair this browser",
  "errorBanners.dismissNot": "Not now",

  "apiError.invalidCredentials": "Invalid name or password.",
  "apiError.invalidTwoFactor": "Invalid or already-used authenticator/recovery code.",
  "apiError.twoFactorChallengeExpired": "Two-factor challenge expired. Enter your password again.",
  "apiError.alreadyEnabled": "Two-factor authentication is already enabled.",
  "apiError.passkeyRequired":
    "That's your only passkey. Add another, or turn off passkey sign-in first.",
  "apiError.passkeyNotConfigured":
    "You don't have a passkey yet. Add one before changing how you sign in.",
  "apiError.tooManySessions":
    "You're already at the session limit for this network from this device. Disconnect first or open from a different device.",
  "apiError.networkBusy": "This network is at capacity. Try again in a few minutes.",
  "apiError.networkUnreachable": {
    one: "We can't reach the network right now. Retry in {n} second.",
    other: "We can't reach the network right now. Retry in {n} seconds.",
  },
  "apiError.networkUnreachableWe": "We can't reach the network right now.",
  "apiError.connectTimeout":
    "Couldn't reach the network — handshake didn't complete. Retry in a few seconds.",
  "apiError.welcomeTimeout": "The network is responding slowly. Wait a minute and try again.",
  "apiError.probeTimeout":
    "Login service had an internal timeout. Please try again — if it persists, contact your operator.",
  "apiError.serviceDegraded": "Login service temporarily unavailable. Please try again.",
  "apiError.dbUnavailable": "The service is momentarily busy. Please try again.",
  "apiError.captchaFailed": "Captcha challenge failed. Please try again.",
  "apiError.captchaRequired": "Verification temporarily unavailable.",
  "apiError.malformedIdent":
    "Ident must be 1–10 characters: letters, digits, dot, dash, or underscore.",
  "apiError.notConnected": "That network isn't in a state to connect or disconnect right now.",
  "apiError.notRegistered": "Still connecting to this network — try again in a moment.",
  "apiError.upstreamUnreachable":
    "Couldn't reach the upstream IRC server. Check the network is up.",
  "apiError.nickInUse": "That nickname isn't available on this network. Pick another one.",
  "apiError.forbidden": "Your account isn't allowed to perform that action.",
  "apiError.notFound": "That network or resource doesn't exist.",
  "apiError.badRequest": "The request was malformed.",
  "apiError.internal": "The server hit an internal error. Please try again.",
  "apiError.unauthorized": "Your session expired. Please log in again.",
  // {fields} comes from the server, in English: "name: is too short; password: is required"
  "apiError.validationFailed": "Please fix: {fields}.",
  "apiError.validationFailedThe": "The request was invalid. Please check your input.",
  "apiError.cannotDisconnectSelf": "You can't disconnect or terminate your own session.",
  "apiError.rateLimited": "You've hit today's theme limit. Try again tomorrow.",
  "apiError.notRaster": "That file isn't a supported image. Use a PNG, JPEG, GIF, or WebP.",
  "apiError.tooLarge": "That image is too large. Pick a smaller file.",
  "apiError.ssrfBlocked":
    "That URL isn't allowed. Use a public image URL, or upload a file instead.",
  "apiError.fetchFailed":
    "Couldn't fetch that image URL. Check the link, or upload a file instead.",
  "apiError.imageReencodeFailed": "That image couldn't be processed. Try a different file.",
  "apiError.tooManyAttempts": "Too many login attempts. Wait a few minutes and try again.",
  "apiError.listFull": "Your watch list for this network is full. Remove an entry first.",
  "apiError.tooLate": "Too late to confirm that order. Give the order again.",
  "apiError.invalidMask": "That ignore mask is not valid. Use a nick or nick!user@host.",
  "apiError.invalidPattern": "That ignore text pattern is not valid. Use * and ? as wildcards.",
  "apiError.sessionTimeout":
    "The network is taking too long to respond. Try again in a few seconds.",
  "apiError.invalid":
    "Couldn't update your read position — that message isn't in this conversation.",
  "apiError.noQueryWindow": "Couldn't update your read position — that conversation is closed.",
  "apiError.alreadyAttached": "You're already connected to that network.",
  "apiError.themeCapReached": "You've reached your theme limit. Delete a theme to make room.",
  "apiError.fileTooLarge":
    "That file is too large. The most you can upload is {size}. Choose a smaller one.",
  "apiError.fileTooLargeThat": "That file is too large. Choose a smaller one.",
  "apiError.metadataStripFailed":
    "We couldn't strip that file's metadata, so it wasn't uploaded. Try a different file.",
  "apiError.insufficientStorage": "Storage is full right now. Ask your operator to free up space.",
  "apiError.unsupportedMediaType": "That file type isn't supported.",
  "apiError.invalidSetting": "That setting value isn't valid. Check it and try again.",
  "apiError.addressingUnusable":
    "Set a static-mapping prefix before switching to mode 2 (static mapping).",
  // {reason} is a code of the server, as it is
  "apiError.addressingUnusableMode":
    "Mode 2 (static mapping) can't be enabled on this server: {reason}.",
  "apiError.addressingUnusableMode2": "Mode 2 (static mapping) can't be enabled on this server.",
  "apiError.forbiddenVhost": "That vhost isn't available to your account.",
  "apiError.sourceNotLocal": "That isn't an address this server can send from.",
  "apiError.alreadyExists": "That already exists.",
  "apiError.lastAdmin": "You can't remove the last admin.",
  "apiError.credentialsPresent": {
    one: "This network still has {n} connected user. Disconnect them before deleting it.",
    other: "This network still has {n} connected users. Disconnect them before deleting it.",
  },
  "apiError.credentialsPresentThis":
    "This network still has connected users. Disconnect them before deleting it.",
  // {signs} is the row of signs that a nick can have: - _ [ ] and so on
  "apiError.malformedNick":
    "That nickname isn't valid. Use up to 30 letters, digits, or {signs}, and don't start with a digit.",
  "apiError.passwordRequired": "This network requires a password.",
  "apiError.passwordMismatch": "That password is incorrect.",
  "apiError.networkNotVisitorEnabled": "This network isn't open to guests.",
  "apiError.networkAmbiguous": "Please choose which network to connect to.",
  "apiError.networkUnconfigured": "Visitor access is disabled on this server.",
  "apiError.sessionPlanResolveFailed":
    "This network isn't fully set up. Ask your operator to check its server settings.",
  "apiError.anonCollision": {
    one: "That name is taken right now. Try again in {n} second.",
    other: "That name is taken right now. Try again in {n} seconds.",
  },
  "apiError.anonCollisionThat": "That name is taken right now. Try again shortly.",
  "apiError.shareTokenExpired": "This share link has expired.",
  "apiError.shareTokenConsumed": "This share link has already been used.",
  "apiError.tooManyDevices":
    "This account already has three devices for this network. Remove one first.",
  "apiError.masterMismatch":
    "Another device started an encryption identity for this network first.",
  "apiError.staleList": "Your device list is out of date. Reload it and try again.",
  "apiError.listedDevice":
    "That device is still on your device list. Remove it from the list first.",
  "apiError.unknownDevice":
    "That device list names a device that is not registered on this network.",
  "apiError.sameDevice": "That is this device. Pick another of your devices.",
  "apiError.keylessDevice":
    "That device has no keys left. It can be reached once it comes back online.",
  "apiError.taken": "That device's key was taken just now. Try again.",
  "apiError.removedDevice": "That device was just removed from your account.",
  "apiError.inboxFull": "That device's encrypted inbox is full.",
  "apiError.request": "That encrypted chat request has changed meanwhile.",
  "apiError.requestsFull":
    "Too many encrypted chat requests are open on this network. Dismiss one first.",
  "apiError.pairingAlreadyJoined":
    "Another browser has already accepted this pairing. Start a new one on your other device.",
  "apiError.pairingOwnRendezvous": "Accept this pairing on your other device, not on this one.",
  "apiError.pairingNotJoined": "No device has accepted this pairing yet.",
  "apiError.pairingNotAParty": "This pairing is between two other devices of your account.",
  "apiError.pairingFull": "This pairing exchanged more than it may. Start it again.",
  "apiError.nickservPassRetired":
    "Your app is out of date — reload, then set the password in Settings → General.",
  "apiError.notInvited": "That invite is already gone.",
  "apiError.invalidLine": "That contains characters that aren't allowed.",
  "apiError.tooLargeThat": "That message is too long to send.",
  "apiError.contractMigrationsPending":
    "The server needs a full restart to apply a database change.",
  "apiError.duplicateMigrationVersions":
    "Two migration files claim the same version; nothing was applied.",
  "apiError.staleCodePath": "The server needs a full restart to pick up the new code.",
  "apiError.staleToolchain":
    "The server needs a full restart: the new release was built on another Erlang or Elixir.",
  "apiError.clientTokenScope":
    "That can only be done from a browser session, not with a client token.",
  "apiError.clientTokenCapReached":
    "You already have the maximum number of client tokens. Revoke one first.",
  "apiError.notHeld": "That file offer is already gone.",

  "channelError.youreSendingToo":
    "You're sending too fast — the server is throttling you. Slow down and try again in a moment.",
  "channelError.noSession": "You're not connected to that network right now.",
  "channelError.notExplicit": "You're not marked away.",
  "channelError.networkNotFound": "That network doesn't exist.",
  "channelError.userNotFound": "Your account couldn't be found. Try logging in again.",
  "channelError.invalidReason": "That away message contains characters that aren't allowed.",
  "channelError.invalidChannel": "That channel name isn't valid.",
  "channelError.invalidNick": "That nickname isn't valid.",
  "channelError.invalidMask": "That ban mask isn't valid.",
  "channelError.invalidLine": "That contains characters that aren't allowed.",
  "channelError.notRegistered": "Still connecting to this network — try again in a moment.",
  "channelError.upstreamUnavailable": "The server didn't accept that — the connection may be down.",
  "channelError.tooLarge": "That's too long to send.",
  "channelError.notFound": "That pattern isn't in your highlight list.",
  "channelError.saveFailed": "Couldn't save your highlight list — try again.",
  "channelError.linksInFlight": "A network map request is already loading — try again in a moment.",
  "channelError.unsupportedListMode": "This network doesn't have that channel list.",
  "channelError.forbidden": "You're not allowed to do that.",
  "channelError.invalidPayload": "That request was malformed. Please try again.",
  "channelError.lookupFailed": "Couldn't look that up right now. Try again.",
  "channelError.notCached": "We don't have that user's details yet — run /whois on them first.",
  "channelError.openFailed": "Couldn't open that conversation. Try again.",
  "channelError.persistFailed": "Couldn't save that change. Try again.",
  "channelError.unknownEvent": "That action isn't supported by the server.",
  "channelError.unknownTopic": "That view isn't available.",
  "channelError.closeFailed": "Couldn't close that conversation. Try again.",
  "channelError.nothingToRecover":
    "There's nothing to recover — no saved identity on this network.",
  "channelError.alreadyIdentified": "You're already identified on this network.",
  "channelError.recoveryInProgress": "Identity recovery is already in progress.",

  "friendlyError.noAnswerServer": "No answer from the server — it may still have gone through.",
  "friendlyError.notConnectedNothing":
    "Not connected, so nothing was sent — try again once the connection is up.",
  "friendlyError.sendFailed": "send failed",

  "networkReconnect.reconnectFailedUnknown": "reconnect failed (unknown error)",

  "serverProtocol.serverSpeaksWire":
    "Server speaks wire protocol {server}, this client needs {client} — some features are unavailable until the server is updated.",

  "transportFailure.noReplyWithin": "no reply within {ms} ms",
  "transportFailure.notConnected": "not connected",

  "uploadFailureMessage.notSignedUpload": "Not signed in, so the upload was refused.",
  "uploadFailureMessage.insufficientStorage":
    "The upload store is full. Ask your server admin to free space, then try again.",
  "uploadFailureMessage.fileTooLarge": "File is too large (max {size}).",
  "uploadFailureMessage.fileTooLargeFile": "File is too large.",
  "uploadFailureMessage.metadataStripFailed":
    "Couldn't remove metadata from that file, so it wasn't uploaded.",
  "uploadFailureMessage.unsupportedMediaType": "That file type isn't supported.",
  "uploadFailureMessage.uploadRejectedTry": "Upload rejected ({code}) — try a different file.",
  "uploadFailureMessage.uploadServiceUnavailable": "Upload service unavailable ({code}). Retry?",
  "uploadFailureMessage.network": "Upload failed — network error. Retry?",
  "uploadFailureMessage.networkUpload":
    "Upload failed — no bytes were sent (network or server unreachable). Retry?",
  "uploadFailureMessage.networkOf":
    "Upload failed — connection dropped ({sent} of {total} MB sent). Retry?",
  "uploadFailureMessage.networkUploadFailed":
    "Upload failed — connection dropped ({sent} MB sent). Retry?",
  "uploadFailureMessage.abort": "Upload cancelled.",
  "uploadFailureMessage.invalidResponse":
    "Upload completed but the server returned an invalid response.",

  "wireDrop.clientCouldNot":
    'This client could not read a "{kind}" update from the server and discarded it — some panes may be out of date.',

  // {kind} and {reason} are for whoever reads the report, in English: "subject profile", "user.id: expected string, got null"
  "wireNarrow.serverSentVersion":
    "the server sent a {kind} this version of the app cannot read — {reason}",
} as const;
