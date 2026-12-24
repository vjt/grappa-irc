// Made by `scripts/po-plugin.ts`, for the build of the service worker only.
declare module "virtual:push-texts" {
  const texts: import("./lib/pushWords").PushTexts;
  export default texts;
}
