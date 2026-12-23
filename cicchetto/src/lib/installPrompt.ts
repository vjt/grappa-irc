// Chrome fires `beforeinstallprompt` very shortly after the page load, when it
// decides that the page can be installed, and again only after a refusal. This
// module keeps the event on `window.__cicInstallPrompt`, where InstallSplash
// finds it when it mounts (InstallSplash listens too, for one that comes later).
//
// It must be the FIRST import of `main.tsx`, and must import nothing that
// reaches `i18n.ts`. That module waits for the language of the page, so all that
// runs after it, the body of `main.tsx` included, runs one download late
// (issue 362): on a slow network the event would be gone and the install button
// with it.
window.addEventListener("beforeinstallprompt", (e) => {
  e.preventDefault();
  window.__cicInstallPrompt = e as Window["__cicInstallPrompt"];
});
