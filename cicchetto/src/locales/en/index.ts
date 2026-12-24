// Issue 362 — the English texts, and with them the keys and the holes of every
// language. One file for each area. A `//` comment on the line above a text
// goes to the translators. After a change here: `bun run update:locales`.
import admin from "./admin";
import chat from "./chat";
import commands from "./commands";
import credits from "./credits";
import e2e from "./e2e";
import errors from "./errors";
import format from "./format";
import irc from "./irc";
import language from "./language";
import login from "./login";
import media from "./media";
import push from "./push";
import radio from "./radio";
import server from "./server";
import settings from "./settings";
import shell from "./shell";

export default {
  ...admin,
  ...chat,
  ...commands,
  ...credits,
  ...e2e,
  ...errors,
  ...format,
  ...irc,
  ...language,
  ...login,
  ...media,
  ...push,
  ...radio,
  ...server,
  ...settings,
  ...shell,
} as const;
