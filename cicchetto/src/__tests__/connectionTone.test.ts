import { expect, it, vi } from "vitest";
import { connectionTone } from "../admin/connectionTone";
import type { ConnectionState } from "../lib/api";

// Any language but English: no text of the catalogue is the English word.
vi.mock("../lib/i18n", async (original) => ({
  ...(await original<typeof import("../lib/i18n")>()),
  t: (key: string) => `‹${key}›`,
}));

it.each([
  ["connected", "ok"],
  ["failing", "danger"],
  ["parked", "warn"],
  ["failed", "danger"],
  [null, "neutral"],
  ["bogus" as ConnectionState, "neutral"],
] as const)("the tone of %s is %s in every language", (state, tone) => {
  expect(connectionTone(state)).toBe(tone);
});
