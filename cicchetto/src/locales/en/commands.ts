// Issue 362 — what the slash commands and the message box answer. The commands,
// their arguments and their syntax are typed: they stay in English.
export default {
  /* src/lib/commands/fanout.ts */
  "cmdFanout.noJoinedChannel": "/{command}: no joined channel on {network}",
  "cmdFanout.sendActionEvery": "Send action to every channel",
  "cmdFanout.sendMessageEvery": "Send message to every channel",
  "cmdFanout.sendChannels": {
    one: "Send to {n} channel on {network}? {channels}",
    other: "Send to {n} channels on {network}? {channels}",
  },
  "cmdFanout.send": "Send",
  "cmdFanout.channelsConfirmSend": {
    one: "/{command}: {n} channel — confirm to send",
    other: "/{command}: {n} channels — confirm to send",
  },
  "cmdFanout.sentChannels": {
    one: "{reason} — sent to {done} of {n} channel",
    other: "{reason} — sent to {done} of {n} channels",
  },
  "cmdFanout.sent": "/{command}: sent to {channels}",

  /* src/lib/commands/highlight.ts */
  "cmdHighlight.highlight": "highlight ({n}): {words}",
  "cmdHighlight.empty": "(empty)",

  /* src/lib/commands/local.ts */
  "cmdLocal.alias": "alias: /{name} → {expansion}",
  "cmdLocal.aliasRemoved": "alias: removed /{name}",
  "cmdLocal.beep": "beep: {sound}",

  /* src/lib/commands/mode.ts */
  // the network; in brackets after cmdMode.grappaCantRead or cmdMode.networkNoList
  "cmdMode.offers": "it offers {modes}",
  // see cmdMode.offers
  "cmdMode.offersNone": "it offers none",
  "cmdMode.grappaCantRead": "grappa can't read this network's +{letter} list",
  "cmdMode.networkNoList": "this network has no +{letter} list",
  "cmdMode.modeViewingAnother":
    "/mode {nick}: viewing another user's modes isn't supported — use /mode <#channel> for a channel, or /mode {own} for your own user modes",
  "cmdMode.yournick": "<yournick>",
  "cmdMode.modeRequiresChannel": "/mode requires a channel — switch to one or use /mode #chan",

  /* src/lib/commands/network.ts */
  "cmdNetwork.reconnectNotConnected":
    "/reconnect: {network} is not connected — use /connect {network}",

  /* src/lib/commands/session.ts */
  "cmdSession.added": "added {entry}",
  "cmdSession.alreadyIgnored": "{entry} is already ignored",
  "cmdSession.ignore": "Ignore:",
  "cmdSession.removed": "removed {entry}",
  "cmdSession.notIgnored": "{entry} was not ignored",
  "cmdSession.unignore": "Unignore:",
  "cmdSession.matching": "{mask} matching {pattern}",
  "cmdSession.notifyWatching": "notify: watching {nicks}",

  /* src/lib/commands/topic.ts */
  "cmdTopic.topicRequiresChannel": "/topic requires a channel — switch to one or use /topic #chan",
  "cmdTopic.topicNoTopic": "/topic {channel} — no topic known; join {channel} first",
  "cmdTopic.topicRequiresChannelSwitch":
    "/topic requires a channel — switch to one or use /topic #chan <text>",
  "cmdTopic.topicDeleteRequires":
    "/topic -delete requires a channel — switch to one or use /topic #chan -delete",

  /* src/lib/commands/window.ts */
  "cmdWindow.cycleNotChannel":
    "/cycle: {target} is not a channel — use /cycle <#channel> [message]",
  "cmdWindow.querySelectedWindows": "/query: selected window's network not found",
  "cmdWindow.queryNickRequired":
    "/query <nick> required (bare /query closes the current query window only)",
  "cmdWindow.queryServicesNick":
    "/query: {nick} is a services nick; responses land in the server window — use /msg {nick} <command>",
  "cmdWindow.equeryNickRequired": "/equery <nick> required",
  "cmdWindow.equeryChannelEncrypted":
    "/equery: {channel} is a channel; an encrypted query is with one nick",
  "cmdWindow.equeryServicesNick": "/equery: {nick} is a services nick",
  "cmdWindow.equeryOwnNick": "/equery: that is your own nick",

  /* src/lib/compose.ts */
  // the box is where you write
  "command.sentLines": "{reason} — sent {sent} of {total} lines; the rest are in the box",
  "command.message": "{reason}; your message is in the window you sent from",
  "command.windowSent":
    "{reason} — sent {sent} of {total} lines; the rest are in the window you sent from",
  "command.restBox": "{reason}; the rest are in the box",
  "command.serverWindowAccepts": "Server window accepts only slash-commands. Try /raw <line>",
  "command.noSession": "no session",
  "command.requiresActiveChannel": "/{command} requires an active channel window",
  "command.networkNotFound": "/{command}: network not found",
  "command.ownNickNetwork": "/{command}: own nick for this network is unknown",
  "command.unhandled": "unhandled",
  "command.stillSendingPrevious": "still sending the previous paste",
  "command.oneMessageAlready": "one message is already waiting — hold on until it goes out",

  /* src/lib/slashCommands.ts */
  "command.requiresLeastOne": "/{command} requires at least one nick",
  "command.requiresNick": "/{command} requires a nick",
  // "on" and "off" are typed: they stay
  "command.unknownSoundTry": "unknown sound: {name} — try on, off, or one of: {sounds}",
  "command.unignoreRequiresMask": "/unignore requires a mask",
  "command.ctcpRequiresTarget": "/ctcp requires a target and a verb",
  "command.requiresMessage": "/{command} requires a message",
  "command.pingRequiresTarget": "/ping requires a target",
  "command.requiresChannelName": "/{command} requires a channel name",
  "command.tooManyArguments": "/{command}: too many arguments (expected /{command} <chan> [key])",
  "command.notChannelSpell":
    '/{command}: "{name}" is not a channel — spell each channel out (e.g. /{command} {example})',
  "command.nickRequiresNew": "/nick requires a new nick",
  "command.msgRequiresNick": "/msg requires <nick> <text>",
  "command.msgRequiresMessage": "/msg requires message text after nick",
  "command.msgPrivateMessages":
    "/msg is for private messages to a nick, not channels. To message {channel}, open its window (or /join {channel}) and type your message there.",
  "command.noticeRequiresTarget": "/notice requires <target> <text>",
  "command.noticeRequiresMessage": "/notice requires message text after the target",
  "command.connectRequiresNetwork": "/connect requires a network slug",
  "command.banRequiresNick": "/ban requires a nick or mask",
  "command.unbanRequiresMask": "/unban requires a mask",
  "command.inviteRequiresNick": "/invite requires a nick",
  "command.whowasRequiresNick": "/whowas requires a nick",
  "command.quoteRequiresRaw": "/quote requires a raw IRC line",
  "command.operRequiresName": "/oper requires <name> <password>",
  "command.operPasswordMust":
    "/oper password must be a single token (IRC OPER takes one whitespace-delimited password)",
  "command.usageAliasName": "usage: /alias <name> <expansion>",
  "command.cantAliasedNeeded": "/{name} can't be aliased — it's needed to manage aliases",
  "command.usageUnaliasName": "usage: /unalias <name>",
  "command.aliasExpansionToo": "alias expansion too deep (chain: {chain})",
  "command.unknownCommand": "unknown command: /{command}",
} as const;
