// Issue 362 — the English texts, and with them the keys and the holes of every
// language. One file for each area. A `//` comment on the line above a text
// goes to the translators. After a change here: `bun run update:locales`.
import chat from "./chat";
import commands from "./commands";
import format from "./format";
import irc from "./irc";
import language from "./language";
import login from "./login";
import settings from "./settings";
import shell from "./shell";

export default {
  ...chat,
  ...commands,
  ...format,
  ...irc,
  ...language,
  ...login,
  ...settings,
  ...shell,
} as const;
