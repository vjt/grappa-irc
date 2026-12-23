// The login page, the install page, the connecting messages, and the ways in and
// out: registration, recovery, a shared session, quitting, deleting the account.
export default {
  "connectingMessages.connectingIrc": "connecting to IRC…",
  "connectingMessages.authenticating": "authenticating…",
  "connectingMessages.waitingWelcomeBanner": "waiting for the welcome banner…",
  "connectingMessages.almostThere": "almost there…",

  "install.installCicchetto": "Install Cicchetto",
  "install.installAppBest":
    "Install the app for the best experience — keeps you logged in and lets you receive notifications when channels you watch get a mention.",
  "install.installing": "Installing…",
  "install.installApp": "Install app",
  // {share} is Safari's own word, translated below. The second "Share" is the same word.
  "install.iosMenu":
    "Tap the menu next to the address (☰ or ⋯), then {share}. If the bar already shows Share, tap that.",
  // As Apple writes it in Safari on an iPhone in this language.
  "install.share": "Share",
  // {add} is "Add to Home Screen", translated below.
  "install.iosAdd": "Tap {add}.",
  // As Apple writes it in Safari on an iPhone in this language.
  "install.add": "Add to Home Screen",
  // {edit} is "Edit Actions", translated below.
  // The arrow is a button that iOS shows after the last one of the row.
  "install.iosMissing":
    "Not in sight? Scroll down, or tap the down arrow at the end of the row. Still missing? Add it with {edit}, at the end of the list.",
  // As Apple writes it at the end of the share sheet of an iPhone in this language.
  "install.editActions": "Edit Actions",
  // {webApp} is "Open as Web App" and {confirm} is "Add", translated below.
  "install.iosConfirm": "Leave {webApp} on and tap {confirm}.",
  // As Apple writes it in Safari on an iPhone in this language.
  "install.openAsWebApp": "Open as Web App",
  // As Apple writes it in Safari on an iPhone in this language: the button that ends it.
  "install.confirmAdd": "Add",
  // {create} is "Install and create shortcut" and {install} is "Install", translated below.
  "install.chrome": "Chrome: tap ⋮, then {create}, then {install}.",
  // As Chrome writes it on Android in this language.
  "install.chromeCreate": "Install and create shortcut",
  // As Chrome writes it on Android in this language.
  "install.chromeInstall": "Install",
  // {more} is "More" and {add} is "Add app to Home screen", translated below.
  "install.firefox": "Firefox: tap ⋮, then {more}, then {add}.",
  // As Firefox writes it on Android in this language.
  "install.firefoxMore": "More",
  // As Firefox writes it on Android in this language.
  "install.firefoxAdd": "Add app to Home screen",
  "install.otherBrowsers":
    "Other browsers: open the menu and look for the entry about the Home screen.",
  "install.notInstallableBrowser":
    'Not installable from this browser yet — use your browser menu\'s "Install" or "Add to Home Screen" option.',
  "install.continueBrowser": "Continue from browser",

  // The checkbox of a session that is deleted when the browser closes.
  "login.incognitoDeleteSession":
    "Incognito — delete this session and its history when I close the browser",
  // It must promise neither more nor less than this: some things survive the session.
  "login.closingBrowserDeletes":
    "Closing the browser deletes this session and its message history. Some things aren't tied to that: files you upload follow their own expiry (1 hour by default here, adjustable up to 72 hours), themes you've published stay in the gallery, your nick stays in the admin audit log, and everyone you talk to keeps their own copy of the conversation.",
  "login.loginFailed": "login_failed",
  "login.captchaUnavailableDisable": "Captcha unavailable. Disable ad-blocker or try again.",
  "login.doesntLookLike": "That doesn't look like a valid email address. Check for typos.",
  "login.pleasePickValid":
    "Please pick a valid nickname — it must start with a letter and contain no spaces.",
  "login.enterAccountName": "Enter your account name or email first.",
  "login.enterRecoveryCode": "Enter your recovery code.",
  "login.wereDisconnectedSending":
    "You were disconnected for sending too fast. Please sign in again.",
  "login.nickEmail": "Nick or email",
  "login.passwordOptional": "Password (optional)",
  "login.leaveBlankJoin":
    "Leave blank to join as a guest. Enter your account password to log into a registered account.",
  // The button when the section is open.
  "login.advanced": "▾ Advanced",
  // The button when the section is closed.
  "login.advanced2": "▸ Advanced",
  "login.realName": "Real name",
  // The IRC term for the user name in nick!ident@host.
  "login.ident": "Ident",
  "login.realNameIdent":
    "Real name and ident are optional and shown to other users. Leave blank to use the defaults.",
  "login.passkey": "Passkey",
  "login.recoveryCode": "Recovery code",
  "login.recoverAccount": "Recover account",
  "login.connect": "Connect",
  "login.twoFactorAuthentication": "two-factor authentication",
  // {reason} is a sentence of its own. It may have no full stop.
  "login.passkeySignDidnt":
    "Passkey sign-in didn't complete. {reason} Use your authenticator or a recovery code instead.",
  // The code comes from an authenticator app, or from the list of recovery codes.
  "login.authenticatorRecoveryCode": "Authenticator or recovery code",
  "login.verify": "Verify",
  "login.back": "Back",

  // The reason of a failed start, when the error has no words.
  "bootErrorBoundary.unknownError": "unknown error",
  "bootErrorBoundary.signing": "Signing in…",
  "bootErrorBoundary.signAgain": "Sign in again",
  "bootErrorBoundary.restarting": "Restarting…",
  "bootErrorBoundary.restartApp": "Restart app",
  "bootErrorBoundary.couldNotLoad": "Could not load Grappa.",
  "bootErrorBoundary.retryLoading": "Retry loading",

  "deleteAccount.deleteAccount": "delete account",
  "deleteAccount.closeDeleteAccountAria": "close delete account",
  "deleteAccount.permanentlyDeletesAccount":
    "this permanently deletes your account and ALL associated data — scrollback, settings, sessions. it cannot be undone.",
  // {text} is the name of the account, to be typed as it is.
  "deleteAccount.typeConfirm": "type {text} to confirm:",
  "deleteAccount.deleteFailed": "delete_failed",
  "deleteAccount.deleteMyAccount": "delete my account forever",

  "recover.identify": "Identifying to services",
  // The last step of the recovery: the network knows the person again.
  "recover.register": "Identity confirmed",
  "recover.nick": "Reclaiming your nick",
  "recover.recover": "Recovering your nick",
  "recover.release": "Releasing the held nick",
  "recover.wrongPassword": "The password didn't match — recovery was refused.",
  "recover.nickUnavailable": "Your nick isn't available to recover right now.",
  "recover.servicesDeclined": "The network's services declined the recovery.",
  "recover.recoveryCouldntCompleted": "Recovery couldn't be completed. Try again.",
  "recover.recoverIdentity": "Recover your identity",
  "recover.closeAria": "close",
  "recover.recoveringRegisteredIdentity": "Recovering your registered identity on {network}.",
  "recover.identityRecovered": "🎉 Your identity is recovered on {network}!",
  "recover.close": "Close",
  "recover.done": "Done",

  "registrationWizard.networkDoesntSupport": "This network doesn't support in-app registration.",
  "registrationWizard.enterValidEmail": "Enter a valid email address.",
  "registrationWizard.passwordMustCharacters": "Password must be {min}–{max} characters.",
  "registrationWizard.pasteConfirmationCode": "Paste the confirmation code from your email.",
  "registrationWizard.registerNick": "Register your nick",
  "registrationWizard.closeAria": "close",
  "registrationWizard.step": "Step {step} of {total}",
  "registrationWizard.registeringNickReserves":
    "Registering your nick reserves it so nobody else can use it, protects your identity, and unlocks registered-only channels on {network}.",
  "registrationWizard.takesMinuteWell":
    "It takes a minute: we'll send your details to the network's NickServ, then you confirm with a code emailed to you.",
  "registrationWizard.emailAddress": "Email address",
  "registrationWizard.nickservEmailsConfirmation": "NickServ emails your confirmation code here.",
  "registrationWizard.exampleComPlaceholder": "you@example.com",
  "registrationWizard.choosePassword": "Choose a password",
  "registrationWizard.youllUseIdentify":
    "You'll use this to identify to NickServ from now on. {min}–{max} characters.",
  "registrationWizard.passwordPlaceholder": "password",
  "registrationWizard.sendingRegistrationNickserv":
    "Sending your registration to NickServ. Read its reply below — it usually says to check your email.",
  "registrationWizard.noReplyYet": "No reply yet. Retry, or continue if you've received an email.",
  "registrationWizard.confirmationCode": "Confirmation code",
  "registrationWizard.checkEmailCode":
    "Check your email for a code from NickServ and paste it below.",
  "registrationWizard.confirmationCodePlaceholder": "confirmation code",
  "registrationWizard.confirmingRegistrationNickserv":
    "Confirming your registration with NickServ…",
  "registrationWizard.noConfirmationYet":
    "No confirmation yet. Retry, or finish verification via the emailed link.",
  "registrationWizard.nickRegistered": "🎉 Your nick is registered on {network}!",
  "registrationWizard.back": "Back",
  "registrationWizard.sending": "Sending…",
  "registrationWizard.retry": "Retry",
  "registrationWizard.next": "Next",
  "registrationWizard.waitingNickservReply": "(waiting for NickServ to reply…)",

  // The link has no code in it.
  "shareConsume.missingToken": "missing_token",
  "shareConsume.consumeFailed": "consume_failed",
  "shareConsume.openingSharedSession": "opening shared session…",
  "shareConsume.contactingServer": "contacting the server…",
  "shareConsume.goLogin": "go to login",

  "shareSession.notAuthenticated": "not_authenticated",
  "shareSession.mintFailed": "mint_failed",
  // The title and the text that the share sheet of the device passes on with the link.
  "shareSession.grappaSession": "grappa session",
  "shareSession.openGrappaSession": "open this grappa session on another device",
  "shareSession.closeAria": "close",
  "shareSession.generatingLink": "generating link…",
  "shareSession.scanCodeAnother": "scan this code on another device to access your session",
  // What a screen reader says of the QR code.
  "shareSession.qrAria": "session QR code",
  "shareSession.alternativelySendYourself": "alternatively, send yourself a link",
  "shareSession.sendLink": "send link…",
  "shareSession.copied": "copied!",
  "shareSession.copy": "copy",
  // {time} is a countdown such as 4:59.
  "shareSession.expires": "expires in {time}",
  "shareSession.singleUseConsumed": "single use — consumed on first open.",

  "accountPassword.enterAccountPassword": "Enter your account password to confirm this change.",

  // {path} is the address that was asked, such as /me.
  "authProxy.signGatewayFront":
    "The sign-in gateway in front of this server redirected {path} — it wants you to sign in again.",

  "homeSessionCopy.grappaKeepsConnected":
    "Grappa keeps you connected to IRC even while this app is closed. Just open it and you're back in your conversations right where you left off — no reconnecting, nothing lost.",
  "homeSessionCopy.belowIrcNetworks": "Below are the IRC networks you can chat on.",
  "homeSessionCopy.channelsWorthLook": "Channels worth a look on {network}:",
  "homeSessionCopy.chatStaysConnected":
    "Your chat stays connected — always. This device stays signed in for 7 days of inactivity; after that you'll sign back in, but Grappa never drops your IRC connection.",
  "homeSessionCopy.asOn":
    "You're registered as {nick} on {network}, so your chat stays connected and your history is kept for good. This device stays signed in for 7 days of inactivity; after that you'll sign back in, but nothing is lost.",
  "homeSessionCopy.youreRegisteredChat":
    "You're registered, so your chat stays connected and your history is kept for good. This device stays signed in for 7 days of inactivity; after that you'll sign back in, but nothing is lost.",
  "homeSessionCopy.youreChattingGuest":
    "You're chatting as a guest. Your session is kept alive for up to 48 hours of inactivity — after that it expires and everything in it is gone.",

  // What happens on "Switch account".
  "lifecycle.leaveCicchettoBrowser":
    "Leave cicchetto in this browser. The bouncer keeps running: your networks stay connected and your scrollback keeps filling, so it is all still here when you come back.",
  // What happens on "Quit IRC", for a person with an account.
  "lifecycle.parkEveryNetwork":
    "Park every network and take the bouncer offline. Your account, its settings and its scrollback survive — log back in whenever you want to reconnect.",
  // What happens on "Quit IRC", for a guest whose nick is registered.
  "lifecycle.parkEveryNetworkTake":
    "Park every network and take the bouncer offline. Your session is registered, so the server keeps it: your nick and its scrollback survive — identify again to come back.",
  // What happens on "Quit IRC", for a guest.
  "lifecycle.leaveIrcEnd":
    "Leave IRC and end this session. It is not registered, so the server DELETES it on the way out — windows, scrollback, settings, all of it, permanently. There is nothing to come back to.",
  "lifecycle.switchAccount": "Switch account",
  "lifecycle.quitIrc": "Quit IRC",
  "lifecycle.eraseAccountEverything":
    "Erase your account and everything on it — networks, settings, scrollback — from the server, permanently. This is not quit: nothing is left to log back into.",
  "lifecycle.eraseRegisteredNick":
    "Erase your registered nick and everything on it — networks, settings, scrollback — from the server, permanently. This is not quit: there is nothing left to identify back to.",

  "passkeys.passkeysNeedSecure":
    "Passkeys need a secure (HTTPS) connection and a browser that supports them.",
  "passkeys.passkeyCreationCancelled": "Passkey creation cancelled",
  "passkeys.passkeyAuthenticationCancelled": "Passkey authentication cancelled",

  // The button, and the title of the window that it opens.
  "share.openAnotherDevice": "open on another device",
} as const;
