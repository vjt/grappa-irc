// The notifications of the operating system. The server sends them in English
// (lib/grappa/push/payload.ex) and the service worker writes them again from here.
export default {
  // The title of a notification. Below it is the message that a person wrote.
  "push.messageTitle": "{sender} in {channel}",
  // The second line of a notification, under "{nick} is online" and the like.
  "push.onNetwork": "on {network}",
  "push.online": "{nick} is online",
  "push.offline": "{nick} went offline",
  // Under the nick of the person who wrote. The message itself cannot be shown.
  "push.encrypted": "encrypted message",
  // Under the nick of the person who asks.
  "push.encryptedRequest": "would like to start an encrypted chat",
  "push.invite": "{nick} is inviting you to {channel}",
} as const;
