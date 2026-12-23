// Exhaustiveness assertion for discriminated-union switches. If the
// switch handles every arm, the parameter type narrows to `never` at
// the default branch and `tsc` accepts the call. If a new arm is
// added without a handler, the parameter type widens away from
// `never` and `tsc` rejects — the build fails before the unhandled
// kind silently drops at runtime.
//
// A file of its own, with no imports: `scripts/check-radio-logos.ts` runs in
// plain bun and reaches it, and everything that reaches `api.ts` reaches
// `i18n.ts`, which only vite can load (`import.meta.glob`).
export function assertNever(x: never): never {
  throw new Error(`unreachable discriminated-union variant: ${JSON.stringify(x)}`);
}
