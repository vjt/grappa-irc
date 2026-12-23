// Issue 362 — the English texts, and with them the keys and the holes of every
// language. One file for each area. A `//` comment on the line above a text
// goes to the translators. After a change here: `bun run update:locales`.
import language from "./language";
import login from "./login";

export default { ...language, ...login } as const;
