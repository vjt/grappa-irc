import { createSignal } from "solid-js";

// Whether the install page (InstallSplash) is over the app. One page, two doors:
// `main.tsx` opens it on a first visit, the login page from its button (issue
// 2778). `main.tsx` mounts it beside the router, so what is under it stays
// mounted.
const [open, setOpen] = createSignal(false);
let opener: HTMLElement | null = null;

export const installPageOpen = open;

/** `from` is the button that opened the page: it has the focus back at the end. */
export function openInstallPage(from: HTMLElement | null): void {
  opener = from;
  setOpen(true);
}

export function closeInstallPage(): void {
  setOpen(false);
  opener?.focus();
  opener = null;
}
