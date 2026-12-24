// Chrome fires `beforeinstallprompt` very shortly after the page load, when it
// decides that the page can be installed, and again only after a refusal. This
// module keeps the event on `window.__cicInstallPrompt`, where InstallSplash
// finds it when it mounts (InstallSplash listens too, for one that comes later).
//
// It is a script of its own in the page, before the one of `main.tsx`: see
// `vite.config.ts`. Do not import it from the application, and import nothing
// here. `i18n.ts` waits for the language of the page, and the bundler can put it
// in a chunk that is shared with a lazy module. Such a chunk runs before all that
// is in the main one, whatever the order of the imports in `main.tsx`: on a slow
// network the event would be gone, and the install button with it (issue 362).
window.addEventListener("beforeinstallprompt", (e) => {
  e.preventDefault();
  window.__cicInstallPrompt = e as Window["__cicInstallPrompt"];
});
