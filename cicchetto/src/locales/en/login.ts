// The login page, the install page and the connecting messages.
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
  // The holes are Safari's own words, translated below: {icon} is ⋯, then "More", "Share" and "Add to Home Screen".
  "install.iosTapMore": "On iOS: tap {icon} {more}, then {share}, then {add}.",
  // As Apple writes it in Safari on an iPhone in this language.
  "install.iosMore": "More",
  // As Apple writes it in Safari on an iPhone in this language.
  "install.iosShare": "Share",
  // As Apple writes it in Safari on an iPhone in this language.
  "install.iosAddHomeScreen": "Add to Home Screen",
  // Next to an arrow that points at the ⋯ button of Safari.
  "install.tapHere": "tap ⋯ here",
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
  // {reason} is a message of its own, in the language of the page. It may have no full stop.
  "login.passkeySignDidnt":
    "Passkey sign-in didn't complete. {reason} Use your authenticator or a recovery code instead.",
  // The code comes from an authenticator app, or from the list of recovery codes.
  "login.authenticatorRecoveryCode": "Authenticator or recovery code",
  "login.verify": "Verify",
  "login.back": "Back",
} as const;
