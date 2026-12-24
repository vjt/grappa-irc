// What grappa says: file transfers, the nick, the link, why a network is not connected.
export default {
  // {reason} is one of the texts below
  "dcc.failed": "{nick}'s file {file} did not arrive: {reason}",
  // the {file} of dcc.failed, when the file has no name
  "dcc.unnamed": "(unnamed)",
  // {reason} is one of the texts below
  "dcc.declined": "DCC offer from {nick} declined: {reason}",
  "dcc.expired": "{nick}'s offer of {file} expired unanswered",
  "dcc.connectRefused": "the offered address refused the connection",
  "dcc.connectTimeout": "the offered address never answered",
  "dcc.idleTimeout": "the sender stopped sending",
  "dcc.short": "the sender closed after {received} of the {declared} bytes it promised",
  "dcc.tooSlow": {
    one: "the sender was too slow: {received} of the {declared} bytes it promised arrived in {n} second",
    other:
      "the sender was too slow: {received} of the {declared} bytes it promised arrived in {n} seconds",
  },
  "dcc.tcp": "the connection failed ({code})",
  "dcc.fs": "it could not be stored ({code})",
  "dcc.passive": "passive (reverse) DCC asks this bouncer to listen, which it never does",
  "dcc.subcommand": "DCC {verb} is not supported",
  "dcc.malformed": "the offer could not be understood",
  "dcc.address": "the offered address is not one this bouncer will dial",
  "dcc.tooLarge": "it is larger than the {n} MB limit for a DCC transfer",
  "dcc.daily": {
    one: "you have already accepted {n} DCC transfer today",
    other: "you have already accepted {n} DCC transfers today",
  },
  "dcc.spool": "there is no room left in the DCC spool",
  "dcc.tooMany": "too many DCC offers are already waiting for an answer",

  "server.keepNickGaveUp": "stopped trying to get nick {nick} back: the server refused it ({code})",
  "server.linkFailure": "upstream connect failed: {reason}",
  // from here to linkClosed: the {reason} of linkFailure, or alone beside the name of a network
  "server.linkRefused": "connection refused",
  // the IRC server never answered
  "server.linkTimeout": "connect timeout",
  "server.linkHostUnreachable": "host unreachable",
  "server.linkNetworkUnreachable": "network unreachable",
  "server.linkReset": "connection reset by peer",
  "server.linkDns": "host not found (DNS)",
  "server.linkClosed": "upstream closed the connection",

  "server.staticMappingNoKnown": "static-mapping: no known client source address",
  "server.staticMappingNoStatic": "static-mapping: no static-mapping prefix configured",
  "server.staticMappingSourceAlias": "static-mapping: source-alias platform not armed",
  // {text} is what the IRC server said
  "server.kLine": "k-line: {text}",
  // {text} is what the IRC server said
  "server.sasl": "sasl: {text}",
  // {text} is what the IRC server said
  "server.killed": "killed: {text}",
  "server.disconnectedAdmin": "disconnected by admin",
  // the user pressed Disconnect, here or on another device
  "server.userDisconnect": "disconnected by you",
} as const;
