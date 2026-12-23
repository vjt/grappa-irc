// The chat: event lines, topic, mentions, members.
export default {
  "members.members": "members ({n})",
  "members.notJoined": "not joined",
  "members.loading": "loading…",

  // "3 messages in 2 channels"; it fills {summary} below
  "mentionsWindow.in": "{messages} in {channels}",
  "mentionsWindow.message": { one: "{n} message", other: "{n} messages" },
  "mentionsWindow.channel": { one: "{n} channel", other: "{n} channels" },
  "mentionsWindow.whileWereAway": "while you were /away — {summary}",
  "mentionsWindow.closeMentionsAria": "Close mentions",
  "mentionsWindow.onlyMostRecent":
    "only the most recent part of this away was searched — older mentions may be missing",

  "messageContextMenu.copy": "Copy",
  "messageContextMenu.reply": "Reply",
  "messageContextMenu.select": "Select…",

  "peerAwayBanner.away": "{nick} is away: {message}",
  "peerAwayBanner.dismissAwayNoticeAria": "Dismiss away notice",

  "chat.wallops": "*** Wallops from {nick}: {text}",
  "chat.globops": "*** Globops from {nick}: {text}",
  // KILL, the IRC operator command; {reason} brings its own space and brackets
  "chat.killed": "*** {nick} killed {target}{reason}",
  "chat.serverError": "*** Server error: {text}",
  "chat.changedHost": "*** {nick} changed host to {host}",
  "chat.invited": "*** {nick} invited you to {channel}",
  // a button at the end of "invited you to #channel"
  "chat.join": "[Join]",
  // a CTCP query that you sent; {target} is a person or a channel
  "chat.to": "→ {query} to {target}",
  "chat.ctcpReply": "← CTCP {verb} reply from {nick}: {text}",
  "chat.ctcpReplyEmpty": "← CTCP {verb} reply from {nick}",
  // {host} is empty, or a space and the address in brackets
  "chat.joined": "* {nick}{host} has joined {channel}",
  // {host} and {reason} bring their own space and brackets, or are empty
  "chat.left": "* {nick}{host} has left {channel}{reason}",
  // {host} and {reason} bring their own space and brackets, or are empty
  "chat.quit": "* {nick}{host} has quit{reason}",
  "chat.nowKnown": "* {nick} is now known as {new}",
  "chat.setsUserMode": "* {nick} sets user mode {modes}",
  "chat.setsMode": "* {nick} sets mode {modes} on {channel}",
  "chat.clearedTopic": "* {nick} cleared the topic",
  "chat.changedTopic": "* {nick} changed topic: {topic}",
  // {reason} brings its own space and brackets, or is empty
  "chat.kicked": "* {nick} kicked {target} from {channel}{reason}",
  "chat.sentEncryptedCannot": {
    one: "*** {nick} sent you {n} encrypted message that cannot be read here",
    other: "*** {nick} sent you {n} encrypted messages that cannot be read here",
  },
  "chat.device": {
    one: "*** {nick} sent you {n} encrypted message that cannot be read on your device {device}",
    other: "*** {nick} sent you {n} encrypted messages that cannot be read on your device {device}",
  },
  "chat.dismissMarkEverything": "Dismiss — mark everything up to here as read",
  "chat.unreadJumpBack": { one: "{n} unread — jump back", other: "{n} unread — jump back" },
  "chat.loadingOlderMessagesAria": "Loading older messages",
  "chat.noMessagesYet": "no messages yet",
  "chat.unreadMessage": { one: "{n} unread message", other: "{n} unread messages" },
  // you did it: the answer to your /invite
  "chat.invited2": "invited {nick} to {channel}",
  "chat.topic": "Topic for {channel}:",
  "chat.encryptedMessageArrivingAria": "an encrypted message from {nick} is arriving",
  "chat.noTopicSet": "No topic set for {channel}",
  "chat.jumpNextMentionAria": "Jump to next mention ({n} below)",
  "chat.scrollBottomAria": "Scroll to bottom",

  "topicBar.noTopicSet": "(no topic set)",
  "topicBar.networkDoesntExist": "That network doesn't exist.",
  "topicBar.youreNotSigned": "You're not signed in.",
  "topicBar.unknownTime": "(unknown time)",
  "topicBar.openMembersSidebarAria": "open members sidebar",
  "topicBar.channelViewModesAria": "channel {channel} — view modes",
  "topicBar.viewChannelModesTitle": "view channel modes",
  "topicBar.expandTopicAria": "expand topic",
  "topicBar.channelTopicAria": "Channel topic",
  "topicBar.channelTopic": "Channel topic: {channel}",
  "topicBar.closeTopicAria": "close topic",
  "topicBar.set": "Set by: {nick} — {time}",
  "topicBar.unknown": "(unknown)",
  "topicBar.editTopicAria": "edit topic",
  "topicBar.setTopicPlaceholder": "Set a topic…",
  "topicBar.cancelEditAria": "cancel edit",
  "topicBar.saveTopicAria": "save topic",

  // {time} is a date with the hour
  "channelTopic.set": "set by {nick} at {time}",
  "channelTopic.set2": "set by {nick}",

  "inviteLink.inviteNetworkNot": "Invite for {network} — that network is not available here.",
  "inviteLink.invite": "Invite for {network} — {reason}",
  "inviteLink.notSigned": "not signed in",

  "subscribe.ctcpPingReply": "CTCP PING reply from {nick}: {ms} ms",
} as const;
