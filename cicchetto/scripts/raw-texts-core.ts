// Issue 362 — the ratchet on English texts written in the code. A text that a
// person reads belongs in `src/locales/en/`, where the other languages can have
// it. Three nets look for the others, and this file is the second:
//
//   1. biome's `noJsxLiterals` sees the text between two tags. The files that
//      still have some are listed in `biome.json` (the last override);
//   2. here: the text between two tags again, because a file on that list can
//      get a new one, the attributes that a person reads or hears, and every
//      string of two words or more. The count of each file is pinned, and may
//      only go down, by lowering its pin in the same commit;
//   3. the pseudo-language of `e2e/tests/issue362-pseudo-language.spec.ts` sees
//      what is left on the screens already done, single words in code included.
//
// This net also keeps the list of the first one honest: a file that has no such
// text left must leave it. A NEW file on that list is not refused by a machine.
// It shows in the review.
//
// Some strings of two words are not for people: a media query, a selector, an
// error that only a developer reads. They are in the pins too. The slice that
// takes the other texts out of a file moves what must stay to EXCLUSIONS, with
// its reason, so that a file that is done reads 0.
import { parseSync } from "vite";
import { compare, type Exclusions, type Pin } from "./ratchet-core";
import PIN from "./raw-texts-pin.json";

export { PIN };

export const EXCLUSIONS: Exclusions & Readonly<Record<string, { readonly why: string }>> = {
  "src/AdminDebugTab.tsx": { count: 29, why: "the measures of the page and of the rain, for whoever develops the client" },
  "src/AdminNetworksTab.tsx": { count: 1, why: "the address of the API behind the form" },
  "src/AdminUsersTab.tsx": { count: 2, why: "the addresses of the API behind two forms" },
  "src/AliasSettings.tsx": { count: 2, why: "two commands with their arguments, as they are typed" },
  "src/BanlistModal.tsx": { count: 1, why: "a command with its arguments, as it is typed" },
  "src/ContextMenu.tsx": {
    count: 2,
    why: "two lines of the diagnostic log, which a developer reads",
  },
  "src/CreditsModal.tsx": { count: 2, why: "the name of the brand, and a CSS selector" },
  "src/CrtSplash.tsx": { count: 2, why: "the banner of the old terminal: a drawing, hidden from a screen reader" },
  "src/DiagFloat.tsx": { count: 20, why: "the diagnostic log and its buttons, which a developer turns on and reads" },
  "src/HomePane.tsx": { count: 1, why: "a command to type in a shell" },
  "src/IgnoresSettings.tsx": { count: 1, why: "a command with its arguments, as it is typed" },
  "src/LinksModal.tsx": { count: 2, why: "two attributes of the drawing, SVG syntax" },
  "src/Login.tsx": {
    count: 3,
    why: "the two names in the logo, and the Error of a branch that cannot be reached: it goes to console.warn, for a developer",
  },
  "src/main.tsx": { count: 1, why: "the Error of a page without its root, which a developer reads" },
  "src/MatrixRain.tsx": { count: 2, why: "a media query, and the font of a canvas" },
  "src/MediaViewerModal.tsx": { count: 2, why: "a CSS transform, and the rel of a link" },
  "src/MircText.tsx": { count: 1, why: "the rel of a link, an HTML token" },
  "src/NickText.tsx": { count: 3, why: "the CSS classes of the prefixes" },
  "src/PasskeySettings.tsx": { count: 1, why: "the Error of a call without a session: the settings do not open without one" },
  "src/PerformSettings.tsx": { count: 4, why: "four IRC lines, as they are typed" },
  "src/ScrollbackPane.tsx": {
    count: 1,
    why: "a line of the diagnostic log, which a developer reads",
  },
  "src/Shell.tsx": { count: 2, why: "the CSS selectors of the two drawers" },
  "src/TotpSettings.tsx": { count: 1, why: "the Error of a call without a session: the settings do not open without one" },
  "src/lib/aliasList.ts": { count: 1, why: "the Error of a call without a session: the settings do not open without one" },
  "src/lib/api.ts": {
    count: 1,
    why: "the message of a refused push: friendlyChannelError shows it only for a code that this client does not know",
  },
  "src/lib/assertNever.ts": { count: 1, why: "the Error of a branch that cannot be reached" },
  "src/lib/beep.ts": { count: 1, why: "the Error of a sound that did not arrive, which a developer reads" },
  "src/lib/bundleHash.ts": { count: 1, why: "the name of a step in a console.warn" },
  "src/lib/captcha.ts": { count: 2, why: "two Errors about the script of the provider, which a developer reads" },
  "src/lib/commandMenu.ts": { count: 1, why: "the Error of a call that must not happen, which a developer reads" },
  "src/lib/commands/topic.ts": { count: 1, why: "a command with its argument, as it is typed" },
  "src/lib/composeAppend.ts": { count: 1, why: "the CSS selector of the message box" },
  "src/lib/creditsBlock.ts": { count: 16, why: "the cow and the thanks: the prose of the credits stays English" },
  "src/lib/creditsFinale.ts": { count: 3, why: "the last line and the manifesto: the prose of the credits stays English" },
  "src/lib/creditsProse.ts": { count: 61, why: "the prose of the credits stays English" },
  "src/lib/customTheme.ts": { count: 1, why: "the names of the fonts, as CSS has them" },
  "src/lib/dayPill.ts": { count: 1, why: "the margins of an IntersectionObserver" },
  "src/lib/e2e/accountStore.ts": {
    count: 1,
    why: "the Error of a record that is not ours, which a developer reads",
  },
  "src/lib/e2e/chatStore.ts": {
    count: 1,
    why: "the Error of a record that is not ours, which a developer reads",
  },
  "src/lib/e2e/client.ts": {
    count: 6,
    why: "three lines of console.warn and three Errors: at most the detail after a sentence of ours",
  },
  "src/lib/e2e/engine.ts": {
    count: 6,
    why: "the Errors of calls that must not happen, which a developer reads",
  },
  "src/lib/e2e/pairingSession.ts": {
    count: 5,
    why: "the names of four steps in a console.warn, and the Error of a call without a channel",
  },
  "src/lib/e2e/sasEmoji.ts": {
    count: 2,
    why: "two names of the table, as the Matrix specification has them: the screen takes the name from the catalogue",
  },
  "src/lib/e2e/wire.ts": {
    count: 12,
    why: "what is wrong in a payload, for whoever reads the console",
  },
  "src/lib/e2eRequests.ts": {
    count: 1,
    why: "the Error of a call without a session: no request can be made without one",
  },
  "src/lib/encryptedChats.ts": {
    count: 2,
    why: "a line of console.warn, and the Error of a call without a session or its network, where no chat is drawn",
  },
  "src/lib/encryptedWindow.ts": {
    count: 3,
    why: "what failed, in the words of a console.warn",
  },
  "src/lib/focusTrap.ts": { count: 1, why: "the CSS selector of what takes the focus" },
  "src/lib/hiddenProbe.ts": { count: 1, why: "a line of the diagnostic log, which a developer reads" },
  "src/lib/keepKeyboard.ts": { count: 3, why: "a CSS selector, and two lines of the diagnostic log" },
  "src/lib/linksLayout.ts": { count: 1, why: "the Error of a call that must not happen, which a developer reads" },
  "src/lib/mediaViewerFrame.ts": { count: 1, why: "the CSS selector of the bars at the top" },
  "src/lib/messageGestures.ts": { count: 1, why: "a line of the diagnostic log, which a developer reads" },
  "src/lib/metadataStrip.ts": { count: 8, why: "what is wrong in a picture: the window says its own sentence" },
  "src/lib/moduleRoot.ts": { count: 1, why: "the Error of a call that must not happen, which a developer reads" },
  "src/lib/notificationPrefs.ts": { count: 2, why: "the Error of a call without a session: the settings do not open without one" },
  "src/lib/nowPlaying.ts": { count: 1, why: "the line of /np: it goes to IRC, to other people" },
  "src/lib/pasteRoute.ts": { count: 1, why: "a media type with its charset" },
  "src/lib/platform.ts": { count: 2, why: "two media queries, CSS syntax" },
  "src/lib/precacheSalt.ts": { count: 2, why: "two Errors of the build, which a developer reads" },
  "src/lib/qr.ts": { count: 5, why: "the pieces of a drawing, SVG syntax" },
  "src/lib/radioLogoPlaceholder.ts": { count: 4, why: "the pieces of a drawing, SVG syntax" },
  "src/lib/radioStations.ts": { count: 42, why: "the names of the stations and of their music" },
  "src/lib/resumeProbe.ts": { count: 1, why: "a line of the diagnostic log, which a developer reads" },
  "src/lib/sidebarWidths.ts": { count: 1, why: "a media query, CSS syntax" },
  "src/lib/swipeRecall.ts": { count: 4, why: "four lines of the diagnostic log, which a developer reads" },
  "src/lib/textResource.ts": { count: 2, why: "two Errors that nobody reads: the viewer says its own sentence" },
  "src/lib/theme.ts": { count: 6, why: "six media queries, CSS syntax" },
  "src/lib/userTopic.ts": { count: 1, why: "a line of the diagnostic log: the user reads a toast" },
  "src/lib/wireNarrow.ts": {
    count: 32,
    why: "the names of the shapes, which go beside the path of the wrong field for whoever reads the report",
  },
  "src/lib/wireValidate.ts": { count: 8, why: "what is wrong in a payload, for whoever reads the console" },
};

type Node = { readonly type: string } & Readonly<Record<string, unknown>>;
const isNode = (value: unknown): value is Node =>
  typeof value === "object" && value !== null && typeof (value as Node).type === "string";

function parse(source: string, file: string): Node {
  const { program, errors } = parseSync(file, source);
  const [error] = errors;
  if (error !== undefined) throw new Error(error.message);
  return program as unknown as Node;
}

const childrenOf = (node: Node): Node[] => Object.values(node).flat().filter(isNode);
/** The name of a variable, of a JSX tag or attribute, or "" for anything longer. */
const nameOf = (node: unknown): string =>
  isNode(node) && typeof node.name === "string" ? node.name : "";

/** The attributes whose text a person reads, or hears from a screen reader. */
const READABLE = new Set(
  "title alt label placeholder aria-label aria-description aria-placeholder aria-roledescription aria-valuetext".split(
    " ",
  ),
);
/** The attributes whose strings are code. */
const TECHNICAL = new Set("class classList style d".split(" "));

/** A string as it is written, with U+0000 where a template has an expression. */
function stringOf(node: Node): string | undefined {
  if (node.type === "Literal") return typeof node.value === "string" ? node.value : undefined;
  if (node.type !== "TemplateLiteral") return undefined;
  const quasis = node.quasis as readonly { readonly value: { readonly raw: string } }[];
  return quasis.map((quasi) => quasi.value.raw).join("\0");
}

const hasWord = (text: string): boolean => /\p{L}/u.test(text);
const hasTwoWords = (text: string): boolean => text.split(/\s+/).filter(hasWord).length > 1;

const skipped = (node: Node): boolean =>
  /^(?:Import|TS(?:Literal|TemplateLiteral)Type$)/.test(node.type) ||
  ((node.type === "ExportNamedDeclaration" || node.type === "ExportAllDeclaration") &&
    isNode(node.source)) ||
  (node.type === "JSXAttribute" && TECHNICAL.has(nameOf(node.name))) ||
  (node.type === "CallExpression" &&
    isNode(node.callee) &&
    nameOf(node.callee.object) === "console");

/** Every string of `source` that looks written for a person. */
export function rawTexts(source: string, file: string): string[] {
  const found: string[] = [];
  const walk = (node: Node, readable: boolean): void => {
    if (skipped(node)) return;
    const between = node.type === "JSXText";
    const text = between ? String(node.value).trim() : stringOf(node);
    if (text !== undefined && (between || readable ? hasWord(text) : hasTwoWords(text))) found.push(text);
    // In `aria-label={open() ? "Close" : f("x")}` "Close" is read, "x" may not be.
    const goesOn =
      node.type === "JSXAttribute"
        ? READABLE.has(nameOf(node.name))
        : readable && /^(?:JSXExpressionContainer|(?:Conditional|Logical)Expression)$/.test(node.type);
    for (const child of childrenOf(node)) walk(child, goesOn);
  };
  walk(parse(source, file), false);
  return found;
}

/** True when `source` has a text between two tags, other than the allowed ones. */
export function hasJsxText(source: string, file: string, allowed: ReadonlySet<string>): boolean {
  const search = (node: Node): boolean => {
    if (node.type === "JSXText") {
      const text = String(node.value).trim();
      return text !== "" && !allowed.has(text);
    }
    return childrenOf(node).some(search);
  };
  return search(parse(source, file));
}

export type Biome = {
  readonly linter: {
    readonly rules: {
      readonly style: {
        readonly noJsxLiterals: { readonly options: { readonly allowedStrings: readonly string[] } };
      };
    };
  };
  readonly overrides: readonly { readonly includes: readonly string[] }[];
};

/** The files of biome's list that have nothing left to be excused for. */
export function staleExceptions(biome: Biome, read: (file: string) => string | undefined): string[] {
  const allowed = new Set(biome.linter.rules.style.noJsxLiterals.options.allowedStrings);
  return (biome.overrides.at(-1)?.includes ?? []).filter((file) => {
    const source = read(file);
    return source === undefined || !hasJsxText(source, file, allowed);
  });
}

export const verdict = (counts: ReadonlyMap<string, number>, pin: Pin, exclusions: Exclusions) =>
  compare(counts, pin, exclusions, {
    unit: "raw text(s)",
    cure: "move the new one(s) to src/locales/en/",
  });

// Known answers. Run by the CLI before any verdict (exit 3 when one fails) and
// by the unit test.
export const CONTROLS: ReadonlyArray<readonly [string, string, readonly string[]]> = [
  ["a string of two words", 'setError("Not found");', ["Not found"]],
  ["a string of one word", 'send("join");', []],
  ["a word and a sign", 'const a = "+ join";', []],
  ["words that are not ASCII", 'const a = "è già";', ["è già"]],
  [
    "a template with words around its hole",
    // biome-ignore lint/suspicious/noTemplateCurlyInString: the control is a template literal, as text
    "f(`Kicked ${nick} out`);",
    ["Kicked \0 out"],
  ],
  // biome-ignore lint/suspicious/noTemplateCurlyInString: the control is a template literal, as text
  ["a path in a template", "f(`/networks/${slug}/channels/${name}`);", []],
  ["one word in a readable attribute", '<a aria-label="Close" />;', ["Close"]],
  [
    "both sides of a condition in a readable attribute",
    '<a title={open() ? "Close" : "Open"} />;',
    ["Close", "Open"],
  ],
  ["a sign in a readable attribute", '<a title="×" />;', []],
  ["a key of the catalogue in a readable attribute", '<a title={t("login.back")} />;', []],
  ["one word in another attribute", '<a type="button" />;', []],
  ["two words in another attribute", '<A hint="Press enter" />;', ["Press enter"]],
  ["classes and styles", '<a class="one two" classList={{ "a b": x }} style="top: 1px" />;', []],
  ["a text between two tags", "<p>\n  Connect <b>×</b>\n</p>;", ["Connect"]],
  ["a line for the console", 'console.warn("not found:", e);', []],
  ["a module and a type", 'import a from "./a b"; type T = "one two";', []],
  ["a handler inside an attribute", '<a onClick={() => say("Not now")} />;', ["Not now"]],
];

export function runSelfTest(): string[] {
  return CONTROLS.flatMap(([name, source, expected]) => {
    const got = rawTexts(source, "control.tsx");
    return got.join("|") === expected.join("|")
      ? []
      : [`${name}: expected [${expected.join("|")}], got [${got.join("|")}]`];
  });
}
