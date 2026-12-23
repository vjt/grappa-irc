import { readFileSync } from "node:fs";
import { render, screen } from "@solidjs/testing-library";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { compile } from "../../scripts/po-core";
import InstallSplash, {
  INSTALL_CHOICE_BROWSER,
  INSTALL_CHOICE_KEY,
  shouldShowInstallSplash,
} from "../InstallSplash";
import en from "../locales/en";
import {
  IPHONE_UA,
  resetPlatformStubs,
  stubIosUserAgent,
  stubMaxTouchPoints,
  stubUserAgent,
} from "./helpers/platformStubs";

const MAC_UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15";
const ANDROID_UA =
  "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Mobile Safari/537.36";

// Push notifications cluster B0 — InstallSplash UX coverage.
//
// Component-level: render shape, primary CTA gating on
// `beforeinstallprompt` event availability, secondary CTA's
// localStorage write + dismiss callback. Pure-predicate
// `shouldShowInstallSplash` covers the parent-side mount gate so
// main.tsx can stay logic-light.

// The texts as they are in the issue, the words of Apple, Google and Mozilla
// between asterisks.
const TEXTS = {
  en: {
    ios: [
      "Tap the menu next to the address (☰ or ⋯), then **Share**. If the bar already shows Share, tap that.",
      "Tap **Add to Home Screen**. Not in sight? Scroll down, or tap the down arrow at the end of the row. Still missing? Add it with **Edit Actions**, at the end of the list.",
      "Leave **Open as Web App** on and tap **Add**.",
    ],
    android: [
      "Chrome: tap ⋮, then **Install and create shortcut**, then **Install**.",
      "Firefox: tap ⋮, then **More**, then **Add app to Home screen**.",
      "Other browsers: open the menu and look for the entry about the Home screen.",
    ],
  },
  it: {
    ios: [
      "Tocca il menu accanto all'indirizzo (☰ o ⋯), poi **Condividi**. Se nella barra c'è già Condividi, tocca quello.",
      "Tocca **Aggiungi alla schermata Home**. Non la vedi? Scorri in basso, o tocca la freccia in giù in fondo alla riga. Manca ancora? Aggiungila con **Modifica azioni**, in fondo all'elenco.",
      "Lascia attivo **Apri come app web** e tocca **Aggiungi**.",
    ],
    android: [
      "Chrome: tocca ⋮, poi **Installa e crea scorciatoia**, poi **Installa**.",
      "Firefox: tocca ⋮, poi **Altro**, poi **Aggiungi app alla schermata principale**.",
      "Altri browser: apri il menu e cerca la voce che parla di schermata Home.",
    ],
  },
  fr: {
    ios: [
      "Touchez le menu à côté de l'adresse (☰ ou ⋯), puis **Partager**. Si la barre affiche déjà Partager, touchez-le.",
      "Touchez **Sur l'écran d'accueil**. Vous ne voyez pas l'option ? Faites défiler vers le bas, ou touchez la flèche vers le bas au bout de la rangée. Toujours absente ? Ajoutez-la avec **Modifier les actions**, à la fin de la liste.",
      "Laissez **Ouvrir comme app web** activé et touchez **Ajouter**.",
    ],
    android: [
      "Chrome : touchez ⋮, puis **Installer et créer un raccourci**, puis **Installer**.",
      "Firefox : touchez ⋮, puis **Plus**, puis **Ajouter l'application à l'écran d'accueil**.",
      "Autres navigateurs : ouvrez le menu et cherchez l'entrée qui parle de l'écran d'accueil.",
    ],
  },
  es: {
    ios: [
      "Toca el menú junto a la dirección (☰ o ⋯) y luego **Compartir**. Si la barra ya muestra Compartir, toca ese botón.",
      "Toca **Añadir a pantalla de inicio**. ¿No la ves? Baja por la lista, o toca la flecha hacia abajo al final de la fila. ¿Sigue sin aparecer? Añádela con **Editar acciones**, al final de la lista.",
      "Deja activado **Abrir como app web** y toca **Añadir**.",
    ],
    android: [
      "Chrome: toca ⋮, luego **Instalar y crear acceso directo** y luego **Instalar**.",
      "Firefox: toca ⋮, luego **Más** y luego **Añadir app a la pantalla de inicio**.",
      "Otros navegadores: abre el menú y busca la opción de la pantalla de inicio.",
    ],
  },
  de: {
    ios: [
      "Tippe auf das Menü neben der Adresse (☰ oder ⋯), dann auf **Teilen**. Zeigt die Leiste schon Teilen, tippe darauf.",
      "Tippe auf **Zu Home-Bildschirm hinzufügen**. Nicht zu sehen? Scrolle nach unten, oder tippe auf den Pfeil nach unten am Ende der Reihe. Fehlt der Eintrag immer noch? Füge ihn mit **Aktionen bearbeiten** am Ende der Liste hinzu.",
      "Lass **Als Web-App öffnen** eingeschaltet und tippe auf **Hinzufügen**.",
    ],
    android: [
      "Chrome: Tippe auf ⋮, dann auf **Installieren und Verknüpfung erstellen**, dann auf **Installieren**.",
      "Firefox: Tippe auf ⋮, dann auf **Mehr**, dann auf **App zum Startbildschirm hinzufügen**.",
      "Andere Browser: Öffne das Menü und suche den Eintrag zum Startbildschirm.",
    ],
  },
};

const items = (list: string) => [...screen.getByTestId(list).querySelectorAll("li")];
const marked = (el: Element): string =>
  [...el.childNodes]
    .map((node) => {
      if (!(node instanceof Element)) return node.textContent;
      if (node.tagName === "STRONG") return `**${node.textContent}**`;
      return node.tagName === "SMALL" ? ` ${marked(node)}` : node.textContent;
    })
    .join("");
const lines = (list: string) => items(list).map(marked);

// The page has its title, its blurb, the one thing that the browser needs, and
// the last button. An arrow or a "tap here" beside them, written or drawn, is
// one thing more. In CSS alone it is for the browser specs.
const expectNothingElse = (shown: string, drawings: number) => {
  const outline = (el: Element | null) =>
    [...(el?.children ?? [])].map((child) => child.className || child.tagName);
  const dialog = screen.getByRole("dialog");
  const card = dialog.querySelector(".install-splash-card");
  expect(outline(dialog.parentElement)).toEqual(["install-splash"]);
  expect(outline(document.body)).toEqual(["DIV"]);
  expect(outline(dialog)).toEqual(["install-splash-card"]);
  expect(outline(card)).toEqual(["H1", "install-splash-blurb", shown, "install-splash-secondary"]);
  expect(document.body.textContent).toBe(
    [...(card?.children ?? [])].map((child) => child.textContent).join(""),
  );
  expect(document.body.querySelectorAll("svg")).toHaveLength(drawings);
};

describe("shouldShowInstallSplash", () => {
  it("returns true when not standalone and no choice stored", () => {
    expect(shouldShowInstallSplash({ isStandalone: false, storedChoice: null })).toBe(true);
  });

  it("returns false when already standalone (PWA-installed)", () => {
    expect(shouldShowInstallSplash({ isStandalone: true, storedChoice: null })).toBe(false);
  });

  it("returns false when user chose 'Continue from browser' previously", () => {
    expect(
      shouldShowInstallSplash({ isStandalone: false, storedChoice: INSTALL_CHOICE_BROWSER }),
    ).toBe(false);
  });

  it("returns true on unrelated localStorage value (defensive)", () => {
    expect(shouldShowInstallSplash({ isStandalone: false, storedChoice: "garbage" })).toBe(true);
  });
});

describe("InstallSplash", () => {
  beforeEach(() => {
    localStorage.clear();
    window.__cicInstallPrompt = undefined;
  });

  afterEach(() => {
    localStorage.clear();
    window.__cicInstallPrompt = undefined;
    resetPlatformStubs();
  });

  it("renders title, blurb, and the secondary CTA", () => {
    render(() => <InstallSplash onDismiss={() => {}} />);
    expect(screen.getByRole("dialog")).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: /Install Cicchetto/i })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /Continue from browser/i })).toBeInTheDocument();
  });

  it("'Continue from browser' writes localStorage and calls onDismiss", () => {
    const onDismiss = vi.fn();
    render(() => <InstallSplash onDismiss={onDismiss} />);
    screen.getByRole("button", { name: /Continue from browser/i }).click();
    expect(localStorage.getItem(INSTALL_CHOICE_KEY)).toBe(INSTALL_CHOICE_BROWSER);
    expect(onDismiss).toHaveBeenCalledTimes(1);
  });

  // #259 — a desktop browser that never fired `beforeinstallprompt` gets a
  // hint about its menu, not a dead disabled button.
  it("a desktop browser with no prompt gets the hint and no Install button", () => {
    // jsdom UA is "Mozilla/5.0 (linux) ... jsdom" — a desktop, no prompt.
    render(() => <InstallSplash onDismiss={() => {}} />);
    expect(screen.queryByRole("button", { name: /Install app/i })).toBeNull();
    expect(screen.getByText(/use your browser menu/i)).toBeInTheDocument();
    expectNothingElse("install-splash-hint", 0);
  });

  it("'Install app' becomes enabled when window.__cicInstallPrompt is pre-set", () => {
    window.__cicInstallPrompt = {
      preventDefault: () => {},
      prompt: vi.fn().mockResolvedValue(undefined),
      userChoice: Promise.resolve({ outcome: "accepted", platform: "web" }),
      platforms: ["web"],
    } as unknown as Window["__cicInstallPrompt"];
    render(() => <InstallSplash onDismiss={() => {}} />);
    expect(screen.getByRole("button", { name: /Install app/i })).not.toBeDisabled();
  });

  it("'Install app' click invokes prompt() and dismisses on accept", async () => {
    const prompt = vi.fn().mockResolvedValue(undefined);
    window.__cicInstallPrompt = {
      preventDefault: () => {},
      prompt,
      userChoice: Promise.resolve({ outcome: "accepted", platform: "web" }),
      platforms: ["web"],
    } as unknown as Window["__cicInstallPrompt"];
    const onDismiss = vi.fn();
    render(() => <InstallSplash onDismiss={onDismiss} />);
    screen.getByRole("button", { name: /Install app/i }).click();
    // Yield to the microtask queue twice (prompt() then userChoice).
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    expect(prompt).toHaveBeenCalledTimes(1);
    expect(onDismiss).toHaveBeenCalledTimes(1);
  });

  it("'Install app' click does NOT dismiss on user-dismissed outcome", async () => {
    window.__cicInstallPrompt = {
      preventDefault: () => {},
      prompt: vi.fn().mockResolvedValue(undefined),
      userChoice: Promise.resolve({ outcome: "dismissed", platform: "web" }),
      platforms: ["web"],
    } as unknown as Window["__cicInstallPrompt"];
    const onDismiss = vi.fn();
    render(() => <InstallSplash onDismiss={onDismiss} />);
    screen.getByRole("button", { name: /Install app/i }).click();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    expect(onDismiss).not.toHaveBeenCalled();
  });

  it("captures a late-firing beforeinstallprompt event after mount", () => {
    render(() => <InstallSplash onDismiss={() => {}} />);
    // #259 graceful hide: no dead button before the event fires (non-iOS,
    // no prompt yet).
    expect(screen.queryByRole("button", { name: /Install app/i })).toBeNull();
    // Simulate Chrome firing the event AFTER mount.
    const event = Object.assign(new Event("beforeinstallprompt"), {
      prompt: vi.fn().mockResolvedValue(undefined),
      userChoice: Promise.resolve({ outcome: "accepted", platform: "web" }),
      platforms: ["web"],
    });
    window.dispatchEvent(event);
    // Now the native Install button appears, enabled.
    expect(screen.getByRole("button", { name: /Install app/i })).not.toBeDisabled();
  });

  // Issue 2778 — on an iPhone a field that keeps it keeps the keyboard too.
  it("takes the focus when it opens", () => {
    render(() => <InstallSplash onDismiss={() => {}} />);
    expect(screen.getByRole("dialog")).toHaveFocus();
  });

  // Issue 2774 — the steps by hand, for a browser that offers no installation.
  it.each([
    ["Safari on an iPhone", IPHONE_UA],
    ["Chrome on an iPhone", IPHONE_UA.replace("Version/17.0", "CriOS/159.0.0.0")],
    ["an iPad, which says it is a Macintosh", MAC_UA],
  ])("%s gets the three steps", (_name, ua) => {
    stubUserAgent(ua);
    stubMaxTouchPoints(5);
    render(() => <InstallSplash onDismiss={() => {}} />);
    expect(lines("install-ios-steps")).toEqual(TEXTS.en.ios);
    expectNothingElse("install-splash-steps", 3);
    expect(screen.queryByTestId("install-android-lines")).toBeNull();
    expect(screen.queryByText(/use your browser menu/i)).toBeNull();
  });

  it("the first step shows its three icons to the eye only", () => {
    stubIosUserAgent();
    render(() => <InstallSplash onDismiss={() => {}} />);
    const [first, ...others] = items("install-ios-steps");
    expect(first?.querySelectorAll('[aria-hidden="true"] svg')).toHaveLength(3);
    expect(others.flatMap((li) => [...li.querySelectorAll("svg")])).toEqual([]);
  });

  it("a real Mac gets the hint, not the steps", () => {
    stubUserAgent(MAC_UA);
    render(() => <InstallSplash onDismiss={() => {}} />);
    expect(screen.queryByTestId("install-ios-steps")).toBeNull();
    expect(screen.getByText(/use your browser menu/i)).toBeInTheDocument();
  });

  it("every step has its pictures, silent and with their place kept", () => {
    stubIosUserAgent();
    render(() => <InstallSplash onDismiss={() => {}} />);
    const pictures = items("install-ios-steps").map((li) =>
      [...li.querySelectorAll("img")].map((img) => {
        expect(img.getAttribute("alt")).toBe("");
        const file = img.getAttribute("src")?.split("/").at(-1);
        return `${file} ${img.getAttribute("width")}x${img.getAttribute("height")}`;
      }),
    );
    expect(pictures).toEqual([
      ["ios-1-bar.webp 672x116", "ios-1-share.webp 672x230"],
      ["ios-2.webp 672x202"],
      ["ios-3.webp 672x397"],
    ]);
  });

  const expectAndroidLines = () => {
    expect(lines("install-android-lines")).toEqual(TEXTS.en.android);
    expectNothingElse("install-splash-steps", 0);
    expect(screen.queryByRole("button", { name: /Install app/i })).toBeNull();
    expect(screen.queryByText(/use your browser menu/i)).toBeNull();
  };

  it("Android with no install prompt gets the three lines", () => {
    stubUserAgent(ANDROID_UA);
    render(() => <InstallSplash onDismiss={() => {}} />);
    expectAndroidLines();
  });

  it("Android with an install prompt gets the button alone, and the lines once it is refused", async () => {
    stubUserAgent(ANDROID_UA);
    window.__cicInstallPrompt = {
      prompt: vi.fn().mockResolvedValue(undefined),
      userChoice: Promise.resolve({ outcome: "dismissed", platform: "web" }),
    } as unknown as Window["__cicInstallPrompt"];
    render(() => <InstallSplash onDismiss={() => {}} />);
    const install = screen.getByRole("button", { name: /Install app/i });
    expect(install).not.toBeDisabled();
    expect(screen.queryByTestId("install-android-lines")).toBeNull();
    expectNothingElse("install-splash-primary", 0);
    install.click();
    await screen.findByTestId("install-android-lines");
    expectAndroidLines();
  });

  // Chrome can offer the installation again as soon as it is refused.
  it("keeps the button when a new prompt comes while the refused one resolves", async () => {
    let refuse = (_choice: { outcome: string; platform: string }) => {};
    window.__cicInstallPrompt = {
      prompt: vi.fn().mockResolvedValue(undefined),
      userChoice: new Promise((resolve) => {
        refuse = resolve;
      }),
    } as unknown as Window["__cicInstallPrompt"];
    render(() => <InstallSplash onDismiss={() => {}} />);
    screen.getByRole("button", { name: /Install app/i }).click();
    const again = vi.fn().mockResolvedValue(undefined);
    window.dispatchEvent(
      Object.assign(new Event("beforeinstallprompt"), {
        prompt: again,
        userChoice: new Promise(() => {}),
      }),
    );
    refuse({ outcome: "dismissed", platform: "web" });
    await new Promise((resolve) => setTimeout(resolve));
    const install = screen.getByRole("button", { name: /Install app/i });
    expect(install).not.toBeDisabled();
    install.click();
    expect(again).toHaveBeenCalledTimes(1);
  });
});

describe("the steps in every language", () => {
  afterEach(() => {
    localStorage.clear();
    resetPlatformStubs();
    vi.resetModules();
  });

  it.each(Object.entries(TEXTS))("%s", async (language, { ios, android }) => {
    localStorage.setItem("cicchetto.language", language);
    vi.resetModules();
    // The texts are chosen when the module loads, so the page and what renders
    // it are loaded again.
    const { render } = await import("@solidjs/testing-library");
    const { default: Page } = await import("../InstallSplash");
    stubIosUserAgent();
    const page = render(() => <Page onDismiss={() => {}} />);
    expect(lines("install-ios-steps")).toEqual(ios);
    page.unmount();
    stubUserAgent(ANDROID_UA);
    render(() => <Page onDismiss={() => {}} />);
    expect(lines("install-android-lines")).toEqual(android);
  });

  it.each(["it", "fr", "es", "de"])("%s has every text of this page", (language) => {
    const { texts } = compile(readFileSync(`src/locales/${language}.po`, "utf8"), language, en);
    const wanted = Object.keys(en).filter((key) => key.startsWith("install."));
    expect(wanted.filter((key) => texts[key] === undefined)).toEqual([]);
  });
});
