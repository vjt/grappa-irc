import { type Component, createSignal, Match, onCleanup, onMount, Switch } from "solid-js";
import iosBar from "./assets/install/ios-1-bar.webp";
import iosShare from "./assets/install/ios-1-share.webp";
import iosAdd from "./assets/install/ios-2.webp";
import iosConfirm from "./assets/install/ios-3.webp";
import { rich, t } from "./lib/i18n";
import { isAndroid, isIos } from "./lib/platform";

// Push notifications cluster B0 (2026-05-14) — pre-PWA install splash.
//
// Shown by itself only when the page is loaded in browser-tab mode (NOT
// installed-to-home-screen) AND the user hasn't previously chosen
// "Continue from browser"; after that, from the button of the login page
// (issue 2778, `lib/installPage.ts`). What it offers depends on the browser (issue
// 2774), in this order:
//
//   1. `beforeinstallprompt` fired (Chromium: Android + desktop) → the
//      "Install app" button, and nothing else.
//   2. iPhone and iPad, any browser → three steps by hand: iOS has no such
//      event, and Web Push works there only for an installed app. The first tap
//      depends on the iOS version and on a layout that a page cannot read, so
//      the step shows the three possible icons and the users find their own.
//   3. Android without the event, or after a refused prompt → one line for
//      Chrome, one for Firefox, one for the others, always all three.
//   4. The rest → a hint about the browser's menu.
//
//   - "Continue from browser" — sets
//     `localStorage["cic.installChoice"] = "browser"` and unmounts
//     so the splash doesn't re-prompt every visit.
//
// The standalone-mode + localStorage guards live in `main.tsx` —
// this component is mounted only when the splash should appear, so
// it doesn't need to re-evaluate the gates.
//
// `beforeinstallprompt` capture: the Window event handler is
// installed by `lib/installPrompt.ts` to catch the early-fire window;
// the captured event is exposed via the `window.__cicInstallPrompt`
// global so this component can read it on mount.

declare global {
  interface Window {
    __cicInstallPrompt?: BeforeInstallPromptEvent;
  }
}

interface BeforeInstallPromptEvent extends Event {
  readonly platforms: string[];
  prompt(): Promise<void>;
  readonly userChoice: Promise<{ outcome: "accepted" | "dismissed"; platform: string }>;
}

export const INSTALL_CHOICE_KEY = "cic.installChoice";
export const INSTALL_CHOICE_BROWSER = "browser";

// Screenshots of an iPhone in English, at twice the size on the page. The
// sentence is enough without them, so they have no `alt` text. The size keeps
// their place while they load.
const Picture: Component<{ src: string; height: number }> = (props) => (
  <img class="install-splash-picture" src={props.src} width={672} height={props.height} alt="" />
);

const IosSteps: Component = () => (
  <ol class="install-splash-steps" data-testid="install-ios-steps">
    <li>
      {rich("install.iosMenu", { share: <strong>{t("install.share")}</strong> })}
      <span class="install-splash-icons" aria-hidden="true">
        {/* The menu with three lines, the three dots, Share. */}
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M4 7h16M4 12h16M4 17h16" />
        </svg>
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M4.3 12a.7.7 0 1 0 1.4 0a.7.7 0 1 0-1.4 0M11.3 12a.7.7 0 1 0 1.4 0a.7.7 0 1 0-1.4 0M18.3 12a.7.7 0 1 0 1.4 0a.7.7 0 1 0-1.4 0" />
        </svg>
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M12 15V3M8 7l4-4 4 4M8 11H5v10h14V11h-3" />
        </svg>
      </span>
      <Picture src={iosBar} height={116} />
      <Picture src={iosShare} height={230} />
    </li>
    <li>
      {rich("install.iosAdd", { add: <strong>{t("install.add")}</strong> })}
      <small>
        {rich("install.iosMissing", { edit: <strong>{t("install.editActions")}</strong> })}
      </small>
      <Picture src={iosAdd} height={202} />
    </li>
    <li>
      {rich("install.iosConfirm", {
        webApp: <strong>{t("install.openAsWebApp")}</strong>,
        confirm: <strong>{t("install.confirmAdd")}</strong>,
      })}
      <Picture src={iosConfirm} height={397} />
    </li>
  </ol>
);

const AndroidLines: Component = () => (
  <ul class="install-splash-steps" data-testid="install-android-lines">
    <li>
      {rich("install.chrome", {
        create: <strong>{t("install.chromeCreate")}</strong>,
        install: <strong>{t("install.chromeInstall")}</strong>,
      })}
    </li>
    <li>
      {rich("install.firefox", {
        more: <strong>{t("install.firefoxMore")}</strong>,
        add: <strong>{t("install.firefoxAdd")}</strong>,
      })}
    </li>
    <li>{t("install.otherBrowsers")}</li>
  </ul>
);

const InstallSplash: Component<{ onDismiss: () => void }> = (props) => {
  const [installPrompt, setInstallPrompt] = createSignal<BeforeInstallPromptEvent | null>(
    window.__cicInstallPrompt ?? null,
  );
  const [installing, setInstalling] = createSignal(false);

  // The early prompt event may have fired BEFORE this component
  // mounted (we capture it at boot in main.tsx) OR after — the latter
  // happens on slow loads where the engagement-heuristic fires post-
  // mount. Listen for the second case so the button activates as
  // soon as Chrome decides we're install-eligible.
  const onPrompt = (e: Event) => {
    e.preventDefault();
    setInstallPrompt(e as BeforeInstallPromptEvent);
  };

  let page: HTMLDivElement | undefined;
  onMount(() => {
    // Out of the field that had it: on an iPhone the keyboard would stay up,
    // over the steps (`lib/keepKeyboard.ts` holds it across a tap on a button).
    page?.focus();
    window.addEventListener("beforeinstallprompt", onPrompt);
  });

  onCleanup(() => {
    window.removeEventListener("beforeinstallprompt", onPrompt);
  });

  const handleInstall = async () => {
    const evt = installPrompt();
    if (evt === null) return;
    setInstalling(true);
    // The event is good for one use, so it goes before the answer: Chrome can
    // fire a new one as soon as the user refuses, and that one must stay.
    setInstallPrompt(null);
    window.__cicInstallPrompt = undefined;
    try {
      await evt.prompt();
      const choice = await evt.userChoice;
      if (choice.outcome === "accepted") {
        // appinstalled fires AFTER this; the splash unmounts via the
        // standalone-mode flip on next render. Eager dismiss here so
        // the splash doesn't linger during the install animation.
        props.onDismiss();
      }
      // If dismissed, the splash stays, with the way by hand.
    } finally {
      setInstalling(false);
    }
  };

  const handleContinueBrowser = () => {
    localStorage.setItem(INSTALL_CHOICE_KEY, INSTALL_CHOICE_BROWSER);
    props.onDismiss();
  };

  // `installing()` keeps the button while `.prompt()` / `userChoice` resolve.
  const showInstallButton = () => installPrompt() !== null || installing();

  return (
    <div
      ref={(el) => {
        page = el;
      }}
      class="install-splash"
      tabindex="-1"
      role="dialog"
      aria-modal="true"
      aria-labelledby="install-splash-title"
    >
      <div class="install-splash-card">
        <h1 id="install-splash-title">{t("install.installCicchetto")}</h1>
        <p class="install-splash-blurb">{t("install.installAppBest")}</p>
        <Switch fallback={<p class="install-splash-hint">{t("install.notInstallableBrowser")}</p>}>
          <Match when={showInstallButton()}>
            <button
              type="button"
              class="install-splash-primary"
              disabled={installing()}
              onClick={handleInstall}
            >
              {installing() ? t("install.installing") : t("install.installApp")}
            </button>
          </Match>
          <Match when={isIos()}>
            <IosSteps />
          </Match>
          <Match when={isAndroid()}>
            <AndroidLines />
          </Match>
        </Switch>
        <button type="button" class="install-splash-secondary" onClick={handleContinueBrowser}>
          {t("install.continueBrowser")}
        </button>
      </div>
    </div>
  );
};

export default InstallSplash;

// Test seam: pure predicate exposed for unit-test coverage of the
// "should the splash be shown?" logic. main.tsx reads the same two
// signals (display-mode + localStorage) before mounting the component.
export function shouldShowInstallSplash(args: {
  isStandalone: boolean;
  storedChoice: string | null;
}): boolean {
  if (args.isStandalone) return false;
  if (args.storedChoice === INSTALL_CHOICE_BROWSER) return false;
  return true;
}
